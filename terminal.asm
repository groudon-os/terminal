// user/apps/terminal/terminal.asm — Standalone Native Hydro Terminal.app Executable (GEX1, Dual-Arch, 100% PIC, Strict W^X)
// Handles (Spec 14 §5):
//   Slot 0..2: Self Proc / VmSpace / Job
//   Slot 3:    HANDLE_WINDOW (ChannelEnd to porygon.gex)
//   Slot 4:    HANDLE_FONTS  (RO VmObj of fonts.gfnt — supports raw or 8-byte length prefix)
//   Slot 5:    HANDLE_ICONS  (RO VmObj of icons.gvp / core_icons.gvp — supports raw or 8-byte length prefix)
//   Slot 7:    HANDLE_SHELL_IO (optional ByteStream to shell.gex console)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/gfx/blit.asm" as blit
import "std/compress/deflate.asm" as deflate
import "std/enc/codec.asm" as codec
import "std/gfx/png.asm" as png
import "std/tui/vt.asm" as vt
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/lib/gfx/vector.asm" as vector
import "user/lib/rayquaza/protocol.asm" as proto
import "user/lib/rayquaza/client.asm" as window
import "user/apps/terminal/terminal_core.asm" as core

if_arch x86
    bits 64
end

export _start

// ============================================================================
// Constants & Runtime State Layout
// ============================================================================

HANDLE_SHELL_IO     = (1 << 16) | 7
KEY_WINDOW          = 1
KEY_SHELL           = 2
KEY_ZOOM_TIMER      = 3
KEY_ALT_BADGE_TIMER = 4
NS_PER_MS           = 1000000
FONT_CACHE_BYTES    = 262144                // >= font.MIN_CACHE_BYTES (192,512 B)
VEC_SCRATCH_BYTES   = 131072                // 128 KiB GVEC icon rasterizer scratch
GVP2_MAGIC_LE       = 0x32505647            // "GVP2"

struct RuntimeState, layout=c
    port_h:        u64                      // +0x00
    vmo_h:         u64                      // +0x08
    vmo_va:        u64                      // +0x10
    vmo_bytes:     u64                      // +0x18
    slot_stride:   u64                      // +0x20
    old_vmo_h:     u64                      // +0x28
    old_vmo_va:    u64                      // +0x30
    old_vmo_bytes: u64                      // +0x38
    fonts_va:      u64                      // +0x40
    fonts_map_len: u64                      // +0x48
    icons_va:      u64                      // +0x50
    icons_map_len: u64                      // +0x58
    native_w:      u32                      // +0x60
    native_h:      u32                      // +0x64
    config_serial: u32                      // +0x68
    pool_gen:      u32                      // +0x6C
    frame_seq:     u32                      // +0x70
    cur_slot:      u32                      // +0x74
    has_fonts:     u32                      // +0x78
    has_shell:     u32                      // +0x7C
    should_exit:   u32                      // +0x80
    last_cursor:   u32                      // +0x84
    zoom_timer_id: u64                      // +0x88
    alt_timer_id:  u64                      // +0x90
end
assert RuntimeState.SIZE == 0x98
assert RuntimeState.ALIGN == 8

// ============================================================================
// Read-Only Data & BSS
// ============================================================================

STR_PROMPT_LEN     = 34

region rodata, alloc, align=8
    str_init_title: byte "Terminal", 0
    str_app_id:     byte "groudon.terminal", 0
    str_bs_echo:    byte 8, ' ', 8, 0
    str_bp_start:   byte 0x1B, "[200~", 0
    str_bp_end:     byte 0x1B, "[201~", 0
    str_prompt:     byte "\n", 0x1B, "[1;32mgroudon", 0x1B, "[0m:", 0x1B, "[1;34m~", 0x1B, "[0m$ "
    assert $ - str_prompt == STR_PROMPT_LEN
    byte 0

    emit deflate.rodata
    emit codec.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit vector.rodata
    emit core.rodata
end

region bss, write, nobits, align=16
    rt:             reserve u8[RuntimeState.SIZE]
    render_res:     reserve u8[core.RenderResources.SIZE]
    term_state:      reserve u8[core.State.SIZE]
    term_cells:      reserve u8[core.MAX_TABS * core.MAX_CELLS * core.Cell.SIZE]
    term_scrollback: reserve u8[core.MAX_TABS * core.SCROLLBACK_CELLS * core.Cell.SIZE]
    term_alt_cells:  reserve u8[core.MAX_TABS * core.MAX_CELLS * core.Cell.SIZE]
    font_svc:        reserve u8[font.Service.SIZE]
    font_cache:      reserve u8[FONT_CACHE_BYTES]
    vec_scratch:     reserve u8[VEC_SCRATCH_BYTES]
    open_req:        reserve u8[proto.OpenRequest.SIZE]
    ev_rx_buf:       reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    port_evs:        reserve u8[16 * ipc.PortEvent.SIZE]
    shell_rx_buf:    reserve u8[2048]
    key_tx_buf:      reserve u8[64]
    clip_buf:        reserve u8[1024]
    damage_rects:    reserve u8[proto.MAX_DAMAGE_RECTS * proto.DamageRect.SIZE]
end

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract free_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_net 0
end

contract flush_frame
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_net 0
end

contract write_raw_shell
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_net 0
end

contract write_shell_bytes
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_net 0
end

contract cancel_timer
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_net 0
end

contract arm_timer
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_net 0
end

contract commit_staged_paste
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_net 0
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // free_vmo(vmo_h, va, bytes)
    align 4
    free_vmo:
        do
            let vh @ abi.s0, va @ abi.s1, bytes @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vh := a0
                va := a1
                bytes := a2
                if va ~= 0 then
                    if bytes ~= 0 then
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, proto.HANDLE_SELF_SPACE
                        a2 := va
                        a3 := bytes
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                if vh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // map_asset_vmo(handle, expected_magic, size_field_off) -> (ret0=payload_ptr, ret1=payload_len)
    // Maps page 0 RO, checks expected_magic at +0 or +8 (optional 8-byte len prefix),
    // remaps full page-aligned byte span RO, and returns payload slice.
    // Returns (0, 0) if handle absent or invalid.
    align 4
    map_asset_vmo:
        do
            let hnd @ abi.s0, magic @ abi.s1, sz_off @ abi.s2, va0 @ abi.s3, hdr_off @ abi.s4, pay_len @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(map_bytes: u64), align 16
                hnd := a0
                magic:32 := a1:32
                sz_off := a2
                va0 = 0
                hdr_off = 0
                pay_len = 0

                // Verify handle is an OBJ_VMOBJ
                a0 = sc.SYS_HANDLE_INSPECT
                a1 := hnd
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                r0 &= 0xFFFF
                if r0 ~= typ.OBJ_VMOBJ then
                    goto .fail
                end

                // Map first 4 KiB page RO to inspect magic + total_bytes
                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := hnd
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                va0 := r0

                // Check magic at +0 or +8 (8-byte length prefix)
                t0:32 = mem32[va0]
                if t0:32 == magic:32 then
                    hdr_off = 0
                else
                    t0:32 = mem32[va0 + 8]
                    if t0:32 == magic:32 then
                        hdr_off = 8
                    else
                        goto .unmap_fail
                    end
                end

                t0 := va0
                t0 += hdr_off
                t0 += sz_off
                pay_len:32 = mem32[t0]
                if pay_len <u 32 then
                    goto .unmap_fail
                end
                movi @t1, 67108864                  // 64 MiB sanity ceiling
                if pay_len >u t1 then
                    goto .unmap_fail
                end

                // Unmap probe page and map full page-aligned asset RO
                a0 = sc.SYS_VM_UNMAP
                movi @a1, proto.HANDLE_SELF_SPACE
                a2 := va0
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                va0 = 0

                t0 := hdr_off
                t0 += pay_len
                t0 += 4095
                movi @t1, typ.PAGE_MASK
                t0 &= t1
                mem64[stack + frame.map_bytes] = t0

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := hnd
                a3 = 0
                a4 := t0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end

                r0 += hdr_off
                r1 := pay_len
                goto .done

            .unmap_fail:
                if va0 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, proto.HANDLE_SELF_SPACE
                    a2 := va0
                    movi @a3, typ.PAGE_SIZE
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .fail:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // init_assets() — maps optional Slot 4 (fonts.gfnt) and Slot 5 (icons.gvp) into render_res
    align 4
    init_assets:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                addr @t0, render_res
                t1 = 0
                mem64[t0 + core.RenderResources.fonts] = t1
                mem64[t0 + core.RenderResources.icons_pack] = t1
                mem64[t0 + core.RenderResources.icons_len] = t1
                addr @t1, vec_scratch
                mem64[t0 + core.RenderResources.scratch] = t1
                movi @t1, VEC_SCRATCH_BYTES
                mem64[t0 + core.RenderResources.scratch_len] = t1

                // 1. Slot 4: HANDLE_FONTS (GFNT1, total_bytes at offset +8)
                movi @a0, proto.HANDLE_FONTS
                movi @a1, font.GFNT_MAGIC_LE
                a2 = 8
                invoke map_asset_vmo
                if r0 ~= 0 then
                    addr @t0, rt
                    mem64[t0 + RuntimeState.fonts_va] = r0
                    mem64[t0 + RuntimeState.fonts_map_len] = r1
                    a2 := r1
                    a1 := r0
                    addr @a0, font_svc
                    addr @a3, font_cache
                    movi @a4, FONT_CACHE_BYTES
                    invoke font.init
                    if r0 == font.OK then
                        addr @t0, rt
                        t1 = 1
                        mem32[t0 + RuntimeState.has_fonts] = t1:32
                        addr @t0, render_res
                        addr @t1, font_svc
                        mem64[t0 + core.RenderResources.fonts] = t1
                    end
                end

                // 2. Slot 5: HANDLE_ICONS (GVP2, total_bytes at offset +24)
                movi @a0, proto.HANDLE_ICONS
                movi @a1, GVP2_MAGIC_LE
                a2 = 24
                invoke map_asset_vmo
                if r0 ~= 0 then
                    addr @t0, rt
                    mem64[t0 + RuntimeState.icons_va] = r0
                    mem64[t0 + RuntimeState.icons_map_len] = r1
                    addr @t0, render_res
                    mem64[t0 + core.RenderResources.icons_pack] = r0
                    mem64[t0 + core.RenderResources.icons_len] = r1
                end
            end
            ret
        end

    // ensure_pool_size(native_w, native_h) -> ret0 = 1 ok, 0 fail
    align 4
    ensure_pool_size:
        do
            let nw @ abi.s0, nh @ abi.s1, sstride @ abi.s2, total_b @ abi.s3, new_vmo @ abi.s4, new_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(areq: u8[proto.AttachBuffersRequest.SIZE]), align 16
                nw:32 := a0:32
                nh:32 := a1:32
                if nw == 0 then
                    nw = 64
                end
                if nh == 0 then
                    nh = 64
                end

                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.vmo_va]
                if t1 ~= 0 then
                    a0:32 = mem32[t0 + RuntimeState.native_w]
                    a1:32 = mem32[t0 + RuntimeState.native_h]
                    if a0:32 == nw:32 then
                        if a1:32 == nh:32 then
                            r0 = 1
                            goto .done
                        end
                    end
                end

                sstride := nw
                sstride <<= 2
                sstride *= nh
                sstride += 4095
                movi @t0, typ.PAGE_MASK
                sstride &= t0
                total_b := sstride
                total_b <<= 1                       // 2 double-buffer slots

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, proto.HANDLE_SELF_JOB
                a2 := total_b
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                new_vmo := r0

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := new_vmo
                a3 = 0
                a4 := total_b
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 := new_vmo
                    a1 = 0
                    a2 = 0
                    invoke free_vmo
                    r0 = 0
                    goto .done
                end
                new_va := r0

                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.pool_gen]
                t1 += 1
                mem32[t0 + RuntimeState.pool_gen] = t1:32

                addr_stack @a2, frame.areq
                a0 = 0
                mem64[a2 + 0] = a0
                mem64[a2 + 8] = a0
                mem32[a2 + proto.AttachBuffersRequest.width] = nw:32
                mem32[a2 + proto.AttachBuffersRequest.height] = nh:32
                a0 := nw
                a0 <<= 2
                mem32[a2 + proto.AttachBuffersRequest.stride_bytes] = a0:32
                a0 = 2
                mem32[a2 + proto.AttachBuffersRequest.buffer_count] = a0:32
                mem64[a2 + proto.AttachBuffersRequest.slot_stride] = sstride
                a0 = proto.PIXEL_ARGB8888_PREMUL
                mem32[a2 + proto.AttachBuffersRequest.pixel_format] = a0:32
                mem32[a2 + proto.AttachBuffersRequest.pool_generation] = t1:32

                movi @a0, proto.HANDLE_WINDOW
                a1 := new_vmo
                invoke window.attach_buffers
                if r0 ~= err.OK then
                    a0 := new_vmo
                    a1 := new_va
                    a2 := total_b
                    invoke free_vmo
                    r0 = 0
                    goto .done
                end

                // Defer releasing previous pool until next present promotes new pool
                addr @t0, rt
                a0 = mem64[t0 + RuntimeState.old_vmo_h]
                a1 = mem64[t0 + RuntimeState.old_vmo_va]
                a2 = mem64[t0 + RuntimeState.old_vmo_bytes]
                if a0 ~= 0 then
                    invoke free_vmo
                    addr @t0, rt
                end
                t1 = mem64[t0 + RuntimeState.vmo_h]
                mem64[t0 + RuntimeState.old_vmo_h] = t1
                t1 = mem64[t0 + RuntimeState.vmo_va]
                mem64[t0 + RuntimeState.old_vmo_va] = t1
                t1 = mem64[t0 + RuntimeState.vmo_bytes]
                mem64[t0 + RuntimeState.old_vmo_bytes] = t1

                mem64[t0 + RuntimeState.vmo_h] = new_vmo
                mem64[t0 + RuntimeState.vmo_va] = new_va
                mem64[t0 + RuntimeState.vmo_bytes] = total_b
                mem64[t0 + RuntimeState.slot_stride] = sstride
                mem32[t0 + RuntimeState.native_w] = nw:32
                mem32[t0 + RuntimeState.native_h] = nh:32
                t1 = 0
                mem32[t0 + RuntimeState.cur_slot] = t1:32
                r0 = 1
            .done:
            end
            ret
        end

    // flush_frame() — repaints dirty terminal rows/chrome and submits inline DamageRects via window.present_damage
    align 4
    flush_frame:
        do
            let slot_i @ abi.s0, dmg_cnt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, rt
            t1 = mem64[t0 + RuntimeState.vmo_va]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, locals(surf: u8[blit.BlitSurface.SIZE]), align 16
                // Sync dynamic OSC title if changed
                addr @t0, term_state
                t1:32 = mem32[t0 + core.State.title_changed]
                if t1:32 ~= 0 then
                    a0 = 0
                    mem32[t0 + core.State.title_changed] = a0:32
                    movi @a0, proto.HANDLE_WINDOW
                    a1 := t0
                    a1 += core.State.title
                    a2:32 = mem32[t0 + core.State.title_len]
                    invoke window.set_title
                end

                // Flip double-buffer slot on full redraw; update current slot in-place for incremental row damage
                addr @a0, term_state
                invoke core.needs_full_repaint
                addr @t0, rt
                slot_i:32 = mem32[t0 + RuntimeState.cur_slot]
                if r0 ~= 0 then
                    slot_i ^= 1
                    mem32[t0 + RuntimeState.cur_slot] = slot_i:32
                end

                a1 = mem64[t0 + RuntimeState.vmo_va]
                if slot_i ~= 0 then
                    t1 = mem64[t0 + RuntimeState.slot_stride]
                    a1 += t1
                end
                a2:32 = mem32[t0 + RuntimeState.native_w]
                a3:32 = mem32[t0 + RuntimeState.native_h]
                a4 := a2
                addr_stack @a0, frame.surf
                invoke blit.blit_surface_init

                addr @a0, term_state
                addr_stack @a1, frame.surf
                addr @a2, render_res
                addr @a3, damage_rects
                invoke core.render_frame
                // Sign-extend i32 return (-1 = nothing dirty, 0 = full, 1..16 = damage rects)
                r0 <<= 32
                r0 >>>= 32
                if r0 <s 0 then
                    goto .done
                end
                dmg_cnt := r0

                addr @t0, rt
                a2:32 = mem32[t0 + RuntimeState.frame_seq]
                a2 += 1
                mem32[t0 + RuntimeState.frame_seq] = a2:32
                a3:32 = mem32[t0 + RuntimeState.config_serial]
                movi @a0, proto.HANDLE_WINDOW
                a1 := slot_i
                if dmg_cnt == 0 then
                    a4 = 0
                    a5 = 0
                else
                    addr @a4, damage_rects
                    a5 := dmg_cnt
                end
                invoke window.present_damage

                // Release deferred old pool now that Porygon promoted the new pool
                addr @t0, rt
                a0 = mem64[t0 + RuntimeState.old_vmo_h]
                if a0 ~= 0 then
                    a1 = mem64[t0 + RuntimeState.old_vmo_va]
                    a2 = mem64[t0 + RuntimeState.old_vmo_bytes]
                    t1 = 0
                    mem64[t0 + RuntimeState.old_vmo_h] = t1
                    mem64[t0 + RuntimeState.old_vmo_va] = t1
                    mem64[t0 + RuntimeState.old_vmo_bytes] = t1
                    invoke free_vmo
                end
            .done:
            end
            ret
        end

    // write_raw_shell(ptr, len) — writes bytes directly to HANDLE_SHELL_IO
    align 4
    write_raw_shell:
        do
            let src @ abi.s0, slen @ abi.s1, sent @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            if a1 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                src := a0
                slen := a1
                sent = 0
                while sent <u slen do
                    a0 = sc.SYS_STREAM_WRITE
                    movi @a1, HANDLE_SHELL_IO
                    a2 := src
                    a2 += sent
                    a3 := slen
                    a3 -= sent
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        break
                    end
                    if r0 == 0 then
                        break
                    end
                    sent += r0
                end
            end
            ret
        end

    // write_shell_bytes(ptr, len) — sends bytes to HANDLE_SHELL_IO (when active tab owns shell) or echoes locally
    align 4
    write_shell_bytes:
        do
            let src @ abi.s0, slen @ abi.s1, sent @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a1 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                src := a0
                slen := a1

                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.has_shell]
                if t1:32 ~= 0 then
                    addr @a0, term_state
                    invoke core.active_tab_is_shell
                    if r0 ~= 0 then
                        a0 := src
                        a1 := slen
                        invoke write_raw_shell
                        goto .done
                    end
                end

                // Local scratch / offline echo for secondary tabs or standalone mode
                sent = 0
                while sent <u slen do
                    t0 = mem8[src + sent]
                    if t0 == 0x0D then
                        addr @a0, term_state
                        addr @a1, str_prompt
                        a2 = STR_PROMPT_LEN
                        invoke core.feed_bytes
                    elseif t0 == 0x0A then
                        addr @a0, term_state
                        addr @a1, str_prompt
                        a2 = STR_PROMPT_LEN
                        invoke core.feed_bytes
                    elseif t0 == 0x7F then
                        addr @a0, term_state
                        addr @a1, str_bs_echo
                        a2 = 3
                        invoke core.feed_bytes
                    elseif t0 >=u 0x20 then
                        addr @a0, term_state
                        a1 := src
                        a1 += sent
                        a2 = 1
                        invoke core.feed_bytes
                    end
                    sent += 1
                end
                invoke flush_frame
            .done:
            end
            ret
        end

    // sync_cursor() — reports cursor shape changes to Porygon via window.set_cursor
    align 4
    sync_cursor:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @a0, term_state
                invoke core.desired_cursor
                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.last_cursor]
                if r0:32 ~= t1:32 then
                    mem32[t0 + RuntimeState.last_cursor] = r0:32
                    a1 := r0
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.set_cursor
                end
            end
            ret
        end

    // cancel_timer(timer_key) — cancels pending one-shot Port timer if armed (0% idle CPU)
    align 4
    cancel_timer:
        do
            let tkey @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                tkey:32 := a0:32
                addr @t0, rt
                a2 = 0
                if tkey:32 == KEY_ZOOM_TIMER then
                    a2 = mem64[t0 + RuntimeState.zoom_timer_id]
                    t1 = 0
                    mem64[t0 + RuntimeState.zoom_timer_id] = t1
                elseif tkey:32 == KEY_ALT_BADGE_TIMER then
                    a2 = mem64[t0 + RuntimeState.alt_timer_id]
                    t1 = 0
                    mem64[t0 + RuntimeState.alt_timer_id] = t1
                end
                if a2 ~= 0 then
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a0 = sc.SYS_PORT_CANCEL
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // arm_timer(timer_key, delay_ms) — cancels any prior instance and arms one-shot SYS_PORT_TIMER
    align 4
    arm_timer:
        do
            let tkey @ abi.s0, dms @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                tkey:32 := a0:32
                dms:32 := a1:32

                a0 := tkey
                invoke cancel_timer

                invoke usys.u_clock_monotonic
                movi @t0, NS_PER_MS
                t1 := dms
                t1 *= t0
                r0 += t1

                a2 := r0
                addr @t0, rt
                a1 = mem64[t0 + RuntimeState.port_h]
                a0 = sc.SYS_PORT_TIMER
                a3 := tkey
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, rt
                    if tkey:32 == KEY_ZOOM_TIMER then
                        mem64[t0 + RuntimeState.zoom_timer_id] = r0
                    elseif tkey:32 == KEY_ALT_BADGE_TIMER then
                        mem64[t0 + RuntimeState.alt_timer_id] = r0
                    end
                end
            end
            ret
        end

    // commit_staged_paste() — drains sanitized staged paste bytes and writes to shell (honoring bracketed paste)
    align 4
    commit_staged_paste:
        do
            let plen @ abi.s0, use_bp @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @a0, term_state
                addr @a1, clip_buf
                movi @a2, 1024
                invoke core.take_pending_paste
                plen := r0
                if plen ~= 0 then
                    addr @a0, term_state
                    invoke core.active_tab_bracketed_paste
                    use_bp := r0
                    if use_bp ~= 0 then
                        addr @a0, str_bp_start
                        a1 = 6
                        invoke write_shell_bytes
                    end
                    addr @a0, clip_buf
                    a1 := plen
                    invoke write_shell_bytes
                    if use_bp ~= 0 then
                        addr @a0, str_bp_end
                        a1 = 6
                        invoke write_shell_bytes
                    end
                end
                invoke flush_frame
            end
            ret
        end

    // dispatch_outcome(action, aux, press_serial)
    align 4
    dispatch_outcome:
        do
            let act @ abi.s0, aux_v @ abi.s1, pser @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                act:32 := a0:32
                aux_v:32 := a1:32
                pser:32 := a2:32

                if act:32 == core.ACTION_CLOSE then
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.close
                    addr @t0, rt
                    t1 = 1
                    mem32[t0 + RuntimeState.should_exit] = t1:32
                elseif act:32 == core.ACTION_TOGGLE_MAX then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 = proto.REQUEST_TOGGLE_MAX
                    invoke window.request_state
                elseif act:32 == core.ACTION_BEGIN_MOVE then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 := pser
                    invoke window.begin_move
                elseif act:32 == core.ACTION_BEGIN_RESIZE then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 := pser
                    a2 := aux_v
                    invoke window.begin_resize
                elseif act:32 == core.ACTION_REPAINT then
                    invoke flush_frame
                elseif act:32 == core.ACTION_CLIPBOARD_COPY then
                    addr @a0, term_state
                    addr @a1, clip_buf
                    movi @a2, 1024
                    invoke core.copy_selection
                    if r0 ~= 0 then
                        a2 := r0
                        movi @a0, proto.HANDLE_WINDOW
                        addr @a1, clip_buf
                        invoke window.clipboard_set
                    end
                    invoke flush_frame
                elseif act:32 == core.ACTION_CLIPBOARD_PASTE then
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.clipboard_get
                elseif act:32 == core.ACTION_RECONFIG_METRICS then
                    addr @a0, term_state
                    addr @t0, render_res
                    a1 = mem64[t0 + core.RenderResources.fonts]
                    invoke core.recalc_metrics
                    invoke flush_frame
                elseif act:32 == core.ACTION_SEND_KEY then
                    if aux_v ~= 0 then
                        addr @a0, key_tx_buf
                        a1 := aux_v
                        invoke write_shell_bytes
                    end
                elseif act:32 == core.ACTION_ARM_TIMER then
                    a0 := aux_v
                    a0 >>= 16
                    a1 := aux_v
                    a1 &= 0xFFFF
                    invoke arm_timer
                    invoke flush_frame
                elseif act:32 == core.ACTION_CANCEL_TIMER then
                    a0 := aux_v
                    invoke cancel_timer
                    invoke flush_frame
                elseif act:32 == core.ACTION_COMMIT_PASTE then
                    invoke commit_staged_paste
                elseif act:32 == core.ACTION_COPY_LAST_OUTPUT then
                    addr @a0, term_state
                    addr @a1, clip_buf
                    movi @a2, 1024
                    invoke core.copy_last_output
                    if r0 ~= 0 then
                        a2 := r0
                        movi @a0, proto.HANDLE_WINDOW
                        addr @a1, clip_buf
                        invoke window.clipboard_set
                    end
                    invoke flush_frame
                elseif act:32 == core.ACTION_RECONFIG_ZOOM then
                    addr @a0, term_state
                    addr @t0, render_res
                    a1 = mem64[t0 + core.RenderResources.fonts]
                    invoke core.recalc_metrics
                    a0 = KEY_ZOOM_TIMER
                    a1 = 1500
                    invoke arm_timer
                    invoke flush_frame
                end
            end
            ret
        end

    // drain_shell_stream() — reads all available bytes from HANDLE_SHELL_IO and repaints dirty rows
    align 4
    drain_shell_stream:
        do
            let got_any @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                got_any = 0
            .read_more:
                a0 = sc.SYS_STREAM_READ
                movi @a1, HANDLE_SHELL_IO
                addr @a2, shell_rx_buf
                movi @a3, 2048
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .finish
                end
                if r1 ~= err.OK then
                    // Peer closed or stream error -> stay open in offline state
                    addr @t0, rt
                    t1 = 0
                    mem32[t0 + RuntimeState.has_shell] = t1:32
                    goto .finish
                end
                if r0 == 0 then
                    goto .finish
                end
                got_any = 1
                a2 := r0
                addr @a0, term_state
                addr @a1, shell_rx_buf
                invoke core.feed_shell_bytes

                // Flush any VT response generated by DSR (e.g. CSI 6n -> ESC[row;colR)
                addr @a0, term_state
                addr @a1, key_tx_buf
                a2 = 64
                invoke core.take_reply
                if r0 ~= 0 then
                    a1 := r0
                    addr @a0, key_tx_buf
                    invoke write_raw_shell
                end
                goto .read_more

            .finish:
                if got_any ~= 0 then
                    invoke flush_frame
                end
            end
            ret
        end

    // handle_window_event(buf_ptr, blen)
    align 4
    handle_window_event:
        do
            let bufp @ abi.s0, blen @ abi.s1, kind @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a1 <u proto.Header.SIZE then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(pout: u8[core.PointerOutcome.SIZE]), align 16
                bufp := a0
                blen := a1
                kind = mem16[bufp + proto.Header.kind]

                if kind == proto.EVENT_CONFIGURED then
                    if blen <u proto.ConfigureEvent.SIZE then
                        goto .done
                    end
                    addr @t0, rt
                    t1:32 = mem32[bufp + proto.Header.serial]
                    mem32[t0 + RuntimeState.config_serial] = t1:32

                    movi @a0, proto.HANDLE_WINDOW
                    a1:32 = mem32[bufp + proto.Header.serial]
                    invoke window.ack_configure

                    addr @a0, term_state
                    a1 := bufp
                    addr @t0, render_res
                    a2 = mem64[t0 + core.RenderResources.fonts]
                    invoke core.configure

                    a0:32 = mem32[bufp + proto.ConfigureEvent.native_width]
                    a1:32 = mem32[bufp + proto.ConfigureEvent.native_height]
                    invoke ensure_pool_size
                    if r0 ~= 0 then
                        invoke flush_frame
                    end

                elseif kind == proto.EVENT_FOCUS then
                    a1:32 = mem32[bufp + proto.Header.aux]
                    kind := a1
                    addr @a0, term_state
                    invoke core.set_focus
                    if kind == 0 then
                        a0 = KEY_ALT_BADGE_TIMER
                        invoke cancel_timer
                    end
                    invoke flush_frame

                elseif kind == proto.EVENT_POINTER then
                    if blen <u proto.PointerEvent.SIZE then
                        goto .done
                    end
                    invoke usys.u_clock_monotonic
                    a2 := r0
                    addr @a0, term_state
                    a1 := bufp
                    addr_stack @a3, frame.pout
                    invoke core.on_pointer
                    invoke sync_cursor

                    addr_stack @t0, frame.pout
                    a0:32 = mem32[t0 + core.PointerOutcome.action]
                    a1:32 = mem32[t0 + core.PointerOutcome.aux]
                    a2:32 = mem32[bufp + proto.PointerEvent.press_serial]
                    invoke dispatch_outcome

                elseif kind == proto.EVENT_KEY then
                    if blen <u proto.KeyEvent.SIZE then
                        goto .done
                    end
                    addr @a0, term_state
                    a1 := bufp
                    addr @a2, key_tx_buf
                    addr_stack @a3, frame.pout
                    invoke core.on_key

                    addr_stack @t0, frame.pout
                    a0:32 = mem32[t0 + core.PointerOutcome.action]
                    a1:32 = mem32[t0 + core.PointerOutcome.aux]
                    a2 = 0
                    invoke dispatch_outcome

                elseif kind == proto.EVENT_CLIPBOARD_DATA then
                    if blen >u proto.Header.SIZE then
                        t0 := blen
                        t0 -= proto.Header.SIZE
                        t1:32 = mem32[bufp + proto.Header.aux]
                        if t1 <u t0 then
                            t0 := t1
                        end
                        if t0 ~= 0 then
                            a2 := t0
                            a1 := bufp
                            a1 += proto.Header.SIZE
                            addr @a0, term_state
                            invoke core.stage_paste
                            if r0:32 == core.ACTION_COMMIT_PASTE then
                                invoke commit_staged_paste
                            elseif r0:32 == core.ACTION_REPAINT then
                                invoke flush_frame
                            end
                        end
                    end

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.close
                    addr @t0, rt
                    t1 = 1
                    mem32[t0 + RuntimeState.should_exit] = t1:32
                end
            .done:
            end
            ret
        end

    // ---- Entry Point ----
    align 4
    _start:
        do
            let ev_cnt @ abi.s0, ev_idx @ abi.s1, ev_key @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Initialize VT500 terminal grid & load optional shared RO font/icon VMOs
            addr @a0, term_state
            addr @a1, term_cells
            addr @a2, term_scrollback
            addr @a3, term_alt_cells
            invoke core.init
            invoke init_assets

            // 2. Create single master Port (0% idle CPU) and bind HANDLE_WINDOW
            a0 = sc.SYS_PORT_CREATE
            movi @a1, proto.HANDLE_SELF_JOB
            a2 = 16
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .exit_now
            end
            addr @t0, rt
            mem64[t0 + RuntimeState.port_h] = r0

            a1 := r0
            a0 = sc.SYS_PORT_BIND
            movi @a2, proto.HANDLE_WINDOW
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_WINDOW
            a5 = 0
            invoke usys.u_syscall5

            // 3. Probe optional Slot 7 (HANDLE_SHELL_IO ByteStream)
            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, HANDLE_SHELL_IO
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                if r0 == typ.OBJ_BYTE_STREAM then
                    addr @t0, rt
                    t1 = 1
                    mem32[t0 + RuntimeState.has_shell] = t1:32
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a0 = sc.SYS_PORT_BIND
                    movi @a2, HANDLE_SHELL_IO
                    a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                    a4 = KEY_SHELL
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end

            addr @t0, rt
            t1:32 = mem32[t0 + RuntimeState.has_shell]
            if t1:32 == 0 then
                addr @a0, term_state
                invoke core.write_offline_banner
            end

            // 4. Open pure-CSD toplevel Terminal window (1024x700 logical, min 600x400)
            addr @a1, open_req
            a0 = 0
            t0 = 0
            while a0 <u proto.OpenRequest.SIZE do
                mem64[a1 + a0] = t0
                a0 += 8
            end
            t0 = proto.ROLE_WINDOW
            mem32[a1 + proto.OpenRequest.role] = t0:32
            t0 = 6
            mem32[a1 + proto.OpenRequest.corner_radius] = t0:32
            t0 = 1024
            mem32[a1 + proto.OpenRequest.width] = t0:32
            t0 = 700
            mem32[a1 + proto.OpenRequest.height] = t0:32
            t0 = 600
            mem32[a1 + proto.OpenRequest.min_width] = t0:32
            t0 = 400
            mem32[a1 + proto.OpenRequest.min_height] = t0:32
            t0 = proto.FLAG_RESIZABLE | proto.FLAG_CLOSABLE | proto.FLAG_MAXIMIZABLE | proto.FLAG_PREMUL_ALPHA | proto.FLAG_ROUNDED_CLIP
            mem32[a1 + proto.OpenRequest.surface_flags] = t0:32
            t0 = 8
            mem32[a1 + proto.OpenRequest.title_len] = t0:32
            t0 = 16
            mem32[a1 + proto.OpenRequest.app_id_len] = t0:32

            addr @a2, str_init_title
            a3 := a1
            a3 += proto.OpenRequest.title
            a0 = 0
            while a0 <u 8 do
                t0 = mem8[a2 + a0]
                mem8[a3 + a0] = t0
                a0 += 1
            end

            addr @a2, str_app_id
            a3 := a1
            a3 += proto.OpenRequest.app_id
            a0 = 0
            while a0 <u 16 do
                t0 = mem8[a2 + a0]
                mem8[a3 + a0] = t0
                a0 += 1
            end

            movi @a0, proto.HANDLE_WINDOW
            invoke window.open

            // 5. Single-Port Blocking Event Loop (0% Idle CPU)
        .wait_loop:
            addr @t0, rt
            t1:32 = mem32[t0 + RuntimeState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_now
            end

            a0 = sc.SYS_PORT_WAIT
            a1 = mem64[t0 + RuntimeState.port_h]
            addr @a2, port_evs
            a3 = 16
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .wait_loop
            end

            // Dispatch any fired one-shot timers (Zoom overlay 1500ms / Alt badges 500ms)
            ev_cnt := r0
            ev_idx = 0
            while ev_idx <u ev_cnt do
                t0 := ev_idx
                t0 <<= 6                    // * ipc.PortEvent.SIZE (64)
                addr @t1, port_evs
                t0 += t1
                ev_key = mem64[t0 + ipc.PortEvent.user_key]
                if ev_key == KEY_ZOOM_TIMER then
                    addr @t0, rt
                    t1 = 0
                    mem64[t0 + RuntimeState.zoom_timer_id] = t1
                    invoke usys.u_clock_monotonic
                    a2 := r0
                    addr @a0, term_state
                    a1 = KEY_ZOOM_TIMER
                    invoke core.on_timer
                    if r0 ~= 0 then
                        invoke flush_frame
                    end
                elseif ev_key == KEY_ALT_BADGE_TIMER then
                    addr @t0, rt
                    t1 = 0
                    mem64[t0 + RuntimeState.alt_timer_id] = t1
                    invoke usys.u_clock_monotonic
                    a2 := r0
                    addr @a0, term_state
                    a1 = KEY_ALT_BADGE_TIMER
                    invoke core.on_timer
                    if r0 ~= 0 then
                        invoke flush_frame
                    end
                end
                ev_idx += 1
            end

            // Drain all queued Porygon window events
        .drain_window:
            movi @a0, proto.HANDLE_WINDOW
            addr @a1, ev_rx_buf
            movi @a2, ipc.CHAN_MAX_MSG_BYTES
            a3 = 0
            invoke window.receive_event
            t0 = err.ERR_AGAIN
            if r1 == t0 then
                goto .check_shell
            end
            if r1 ~= err.OK then
                goto .exit_now
            end
            a1 := r0
            addr @a0, ev_rx_buf
            invoke handle_window_event
            addr @t0, rt
            t1:32 = mem32[t0 + RuntimeState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_now
            end
            goto .drain_window

        .check_shell:
            addr @t0, rt
            t1:32 = mem32[t0 + RuntimeState.has_shell]
            if t1:32 ~= 0 then
                invoke drain_shell_stream
            end
            goto .wait_loop

        .exit_now:
            addr @t0, rt
            a0 = mem64[t0 + RuntimeState.vmo_h]
            a1 = mem64[t0 + RuntimeState.vmo_va]
            a2 = mem64[t0 + RuntimeState.vmo_bytes]
            invoke free_vmo

            addr @t0, rt
            a0 = mem64[t0 + RuntimeState.old_vmo_h]
            a1 = mem64[t0 + RuntimeState.old_vmo_va]
            a2 = mem64[t0 + RuntimeState.old_vmo_bytes]
            invoke free_vmo

            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
        .spin:
            a0 = sc.SYS_THREAD_YIELD
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            goto .spin
        end

    emit usys.text
    emit blit.text
    emit deflate.text
    emit codec.text
    emit png.text
    emit vt.text
    emit math.text
    emit color.text
    emit surface.text
    emit effects.text
    emit font.text
    emit vector.text
    emit window.text
    emit core.text
end
