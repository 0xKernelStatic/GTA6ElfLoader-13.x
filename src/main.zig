const std = @import("std");
const c = @import("c");
const l = @import("loader.zig");
const report = @import("report.zig");
const notify = @import("notify.zig");
const elfload = @import("elfload.zig");
const assets = @import("assets.zig");
const stub = @import("stub.zig");

fn copyIn(pid: c_int, buf: []const u8, addr: u64) c_int {
    return c.kernel_proc_copyin(pid, @ptrCast(buf.ptr), @intCast(addr), buf.len);
}

fn copyOut(pid: c_int, addr: u64, buf: []u8) c_int {
    return c.kernel_proc_copyout(pid, @intCast(addr), @ptrCast(buf.ptr), buf.len);
}

fn disarmGot(pid: c_int, real: u64) void {
    const slot = l.GOTP;
    var cur: u64 = 0;
    _ = copyOut(pid, slot, std.mem.asBytes(&cur));
    if (cur != l.CA) {
        report.RF("disarm_got: GOT=0x{x} (no es CA, dejar)\n", .{cur});
        return;
    }

    _ = c.kernel_mprotect(pid, @intCast(slot & ~@as(u64, 0x3fff)), 0x4000, 3);
    var nv: u64 = real;
    _ = copyIn(pid, std.mem.asBytes(&nv), slot);
    var now: u64 = 0;
    _ = copyOut(pid, slot, std.mem.asBytes(&now));
    report.RF("disarm_got: 0x{x} -> 0x{x} {s}\n", .{ cur, now, if (now == real) "OK" else "FAIL" });
}

// ~1 h at one 200 ms scan per try. Finite so the no-GTA abort stays reachable
// when the payload is run without a game.
const GTA_WAIT_TRIES: usize = 18_000;

fn findGtaLoops(tries: usize) ?c_int {
    var t: usize = 0;
    while (t < tries) : (t += 1) {
        var p: c_int = 1;
        while (p < 1500) : (p += 1) {
            const proc = c.kernel_get_proc(p);
            if (proc == 0) continue;
            var comm: [40]u8 = @splat(0);
            if (c.kernel_copyout(proc + 0x5e4, &comm, 32) != 0) continue;
            if (std.mem.indexOf(u8, &comm, "eboot") != null) return p;
        }
        _ = l.sceKernelUsleep(200_000);
    }
    return null;
}

fn run() void {
    report.RF("=== gta6menuloader (1-shot, per-frame {s}) ===\n", .{l.TRIG_NAME});

    l.gta = findGtaLoops(GTA_WAIT_TRIES) orelse {
        report.R("no gta (lanza GTA VI primero)\n");
        notify.toast("GTA6 loader: no GTA VI process");
        return;
    };
    report.RF("gta pid={d}\n", .{l.gta});

    assets.placeAllFiles();

    var hpad: u32 = 0;
    var hlibc: u32 = 0;
    var hkernel: u32 = 0;
    var hvo: u32 = 0;
    _ = c.kernel_dynlib_handle(l.gta, "libScePad.sprx", &hpad);
    _ = c.kernel_dynlib_handle(l.gta, "libkernel.sprx", &hkernel);
    if (c.kernel_dynlib_handle(l.gta, "libSceLibcInternal.sprx", &hlibc) != 0)
        _ = c.kernel_dynlib_handle(l.gta, "libc.prx", &hlibc);
    _ = c.kernel_dynlib_handle(l.gta, l.TRIG_LIB, &hvo);

    var mmapfn: u64 = @bitCast(c.kernel_dynlib_dlsym(l.gta, hlibc, "mmap"));
    if (mmapfn == 0) mmapfn = @bitCast(c.kernel_dynlib_dlsym(l.gta, hkernel, "mmap"));

    var real_submit: u64 = 0;
    const present = c.kernel_dynlib_dlsym(l.gta, hvo, l.TRIG_SYM);
    if (present != 0) real_submit = @bitCast(present);
    {
        var gv: u64 = 0;
        _ = copyOut(l.gta, l.GOTP, std.mem.asBytes(&gv));
        if (real_submit == 0 and gv >= 0x800000000) real_submit = gv;
    }
    report.RF("mmap=0x{x} GOT[submit@0x{x}] real=0x{x}\n", .{ mmapfn, l.GOTP, real_submit });
    if (mmapfn == 0) {
        report.R("no mmap fn -> abort\n");
        notify.toast("GTA6 loader: mmap not found");
        return;
    }
    if (real_submit == 0) {
        report.R("no real submitFlip (GOT vacío y dlsym falló) -> abort (no armo: rompería el frame)\n");
        notify.toast("GTA6 loader: present fn not found");
        return;
    }

    elfload.loadElf() catch |err| {
        report.R(switch (err) {
            error.OpenFailed => "cannot open payload (probé /data/GTA6Menu/ y /data/)\n",
            error.SelfConvert => "self2elf fallo\n",
            error.BadElf => "bad elf\n",
        });
        notify.toast("GTA6 loader: payload load failed");
        return;
    };
    {
        const m = elfload.symOffset("module_start");
        l.g_ms_off = m orelse 0x10;
        report.RF("entry off=0x{x} ({s})\n", .{ l.g_ms_off, if (m != null) "module_start/symtab" else "_init/prx" });
    }

    {
        const lo = elfload.menuLeftover(l.gta);
        var gpad: u64 = 0;
        var gsfl: u64 = 0;
        var gpad_in: c_int = 0;
        var gsfl_in: c_int = 0;
        var i: usize = 0;
        while (i < 6) : (i += 1) {
            var a: u64 = 0;
            var b: u64 = 0;
            _ = copyOut(l.gta, 0x400000 + 0xA3EA780, std.mem.asBytes(&a));
            _ = copyOut(l.gta, l.GOTP, std.mem.asBytes(&b));
            gpad = a;
            gsfl = b;
            if (a >= l.BASE and a < l.BASE + l.SPAN) gpad_in = 1;
            if (b >= l.BASE and b < l.BASE + l.SPAN) gsfl_in = 1;
            _ = l.sceKernelUsleep(20_000);
        }
        report.RF("guard: leftover@BASE+0x10={d} GOT[pad]=0x{x}(inBASE={d}) GOT[sfl]=0x{x}(inBASE={d})\n", .{ @as(c_int, @intFromBool(lo)), gpad, gpad_in, gsfl, gsfl_in });
        if (lo or gpad_in != 0 or gsfl_in != 0) {
            report.R("ABORT: menú PREVIO aún cargado+hookeado en BASE. mmap MAP_FIXED lo borraría\n" ++
                "=> crash. RELANZA GTA VI (proceso limpio) y re-corre. NO he tocado memoria del juego.\n");
            notify.toast("GTA6 loader: stale menu in BASE");
            return;
        }
    }

    const blob = stub.buildStub(mmapfn, real_submit);
    report.RF("stub len={d}\n", .{blob.len});
    const pre = c.kernel_get_vmem_protection(l.gta, @intCast(l.BASE), 0x1000);
    report.RF("preprot(BASE)={d}\n", .{pre});

    {
        var z: u8 = 0;
        var q: u64 = 0;
        _ = copyIn(l.gta, std.mem.asBytes(&z), l.ST_STATE);
        _ = copyIn(l.gta, std.mem.asBytes(&q), l.ST_MMRET);
        _ = copyIn(l.gta, std.mem.asBytes(&q), l.ST_RV);
        _ = copyIn(l.gta, std.mem.asBytes(&q), l.ST_FIRE);
    }

    const mp_ca = c.kernel_mprotect(l.gta, @intCast(l.CA), 0x1000, 7);
    const w = copyIn(l.gta, blob, l.CA);

    var chk: [600]u8 = @splat(0);
    _ = copyOut(l.gta, l.CA, chk[0..blob.len]);
    const same = std.mem.eql(u8, chk[0..blob.len], blob);

    const got_page = l.GOTP & ~@as(u64, 0x3fff);
    const mp_got = c.kernel_mprotect(l.gta, @intCast(got_page), 0x4000, 3);
    var ca: u64 = l.CA;
    const gw = copyIn(l.gta, std.mem.asBytes(&ca), l.GOTP);
    var got: u64 = 0;
    _ = copyOut(l.gta, l.GOTP, std.mem.asBytes(&got));

    report.RF("mpCA={d} cpCA={d} verify={d} mpGOT={d} GOTwrite={d} GOT=0x{x}(want CA=0x{x})\n", .{ mp_ca, w, @as(c_int, @intFromBool(same)), mp_got, gw, got, l.CA });
    if (w != 0 or !same or gw != 0 or got != l.CA) {
        report.R("ARM FAILED (stub/GOT) -> abort (no toco nada más)\n");
        notify.toast("GTA6 loader: ARM failed");
        return;
    }
    report.R("ARMED (per-frame ");
    report.R(l.TRIG_NAME);
    report.R("). esperando mmap del juego...\n");
    notify.toast("GTA6 loader: ARMED");

    var state: c_int = -1;
    var i: usize = 0;
    while (i < 2400) : (i += 1) {
        var s: u8 = 0;
        _ = copyOut(l.gta, l.ST_STATE, std.mem.asBytes(&s));
        state = s;
        if (s == 1) break;
        _ = l.sceKernelUsleep(25_000);
    }
    report.RF("STATE(after mmap wait)={d}\n", .{state});
    if (state != 1) {
        report.R("ABORT: ");
        report.R(l.TRIG_NAME);
        report.R(" NO se invocó (el juego NO está in-game/renderizando, o presenta por otro slot). Desarmo y salgo limpio.\n");
        disarmGot(l.gta, real_submit);
        notify.toast("GTA6 loader: present hook did not fire");
        return;
    }

    {
        const phoff = l.readU64(elfload.elf[0x20..]);
        const phent = l.readU16(elfload.elf[0x36..]);
        const phnum = l.readU16(elfload.elf[0x38..]);

        elfload.nload = 0;
        var maxend: u64 = 0;
        var dyno: u64 = 0;
        var dyfs: u64 = 0;
        var pi: usize = 0;
        while (pi < phnum) : (pi += 1) {
            const ph = elfload.elf[phoff + @as(u64, @intCast(pi)) * phent ..];
            const kind = l.readU32(ph);
            const off = l.readU64(ph[8..]);
            const va = l.readU64(ph[0x10..]);
            const fs = l.readU64(ph[0x20..]);
            if (kind == 1 and elfload.nload < 16) {
                elfload.Loff[elfload.nload] = off;
                elfload.Lva[elfload.nload] = va;
                elfload.Lfs[elfload.nload] = fs;
                elfload.nload += 1;
                const ms = l.readU64(ph[0x28..]);
                if (va + ms > maxend) maxend = va + ms;
            }
            if (kind == 2) {
                dyno = off;
                dyfs = fs;
            }
        }
        report.RF("LOADs={d} span_need=0x{x} span_have=0x{x} {s}\n", .{ elfload.nload, maxend, l.SPAN, if (maxend > l.SPAN) "** TOO SMALL — sube SPAN, el BSS no cabe **" else "ok" });

        var strtab: u64 = 0;
        var symtab: u64 = 0;
        var rela: u64 = 0;
        var relasz: u64 = 0;
        var relaent: u64 = 24;
        var jmprel: u64 = 0;
        var pltrelsz: u64 = 0;
        var nneed: usize = 0;
        var needroff: [16]u64 = @splat(0);
        var o: u64 = dyno;
        while (o + 16 <= dyno + dyfs) : (o += 16) {
            const tag = l.readU64(elfload.elf[o..]);
            const val = l.readU64(elfload.elf[o + 8 ..]);
            switch (tag) {
                0 => break,
                5 => strtab = val,
                6 => symtab = val,
                7 => rela = val,
                8 => relasz = val,
                9 => relaent = val,
                0x17 => jmprel = val,
                2 => pltrelsz = val,
                1 => {
                    if (nneed < 16) {
                        needroff[nneed] = val;
                        nneed += 1;
                    }
                },
                else => {},
            }
        }

        const str_o = elfload.v2o(strtab) orelse {
            report.R("strtab/symtab not in LOAD\n");
            disarmGot(l.gta, real_submit);
            notify.toast("GTA6 loader: bad ELF (no dynsym)");
            return;
        };
        const sym_o = elfload.v2o(symtab) orelse {
            report.R("strtab/symtab not in LOAD\n");
            disarmGot(l.gta, real_submit);
            notify.toast("GTA6 loader: bad ELF (no dynsym)");
            return;
        };
        elfload.str_o = str_o;
        elfload.sym_o = sym_o;

        var k: usize = 0;
        while (k < nneed) : (k += 1) {
            const nm: [*:0]const u8 = @ptrCast(elfload.elf[elfload.str_o + needroff[k] ..].ptr);
            elfload.addNeededHandle(nm);
        }
        elfload.addHandle("libkernel.sprx");
        elfload.addHandle("libSceLibcInternal.sprx");
        report.RF("handles={d}\n", .{elfload.handleCount()});

        const mp = c.kernel_mprotect(l.gta, @intCast(l.BASE), @intCast(l.SPAN), 7);
        const px = c.kernel_get_vmem_protection(l.gta, @intCast(l.BASE), 0x1000);
        report.RF("mprotect={d} postprot={d} (want 7)\n", .{ mp, px });
        if (px != 7) {
            report.R("ABORT: BASE no mapeado/RWX (mmap del stub no aterrizó). Desarmo y salgo limpio.\n");
            disarmGot(l.gta, real_submit);
            notify.toast("GTA6 loader: BASE not RWX");
            return;
        }

        var zero: [0x8000]u8 = @splat(0);
        var ci: usize = 0;
        while (ci < phnum) : (ci += 1) {
            const ph = elfload.elf[phoff + @as(u64, @intCast(ci)) * phent ..];
            if (l.readU32(ph) != 1) continue;
            const off = l.readU64(ph[8..]);
            const va = l.readU64(ph[0x10..]);
            const fs = l.readU64(ph[0x20..]);
            const ms = l.readU64(ph[0x28..]);
            const a = l.BASE + va;
            var z: u64 = 0;
            while (z < ms) : (z += zero.len) {
                const n = @min(ms - z, zero.len);
                _ = copyIn(l.gta, zero[0..n], a + z);
            }
            _ = copyIn(l.gta, elfload.elf[off..][0..@intCast(fs)], a);
        }

        var nrel: c_int = 0;
        if (rela != 0 and relasz != 0) {
            const ro = elfload.v2o(rela) orelse 0;
            var oo: u64 = 0;
            while (oo + relaent <= relasz) : (oo += relaent) {
                elfload.doReloc(elfload.elf[ro + oo ..]);
                nrel += 1;
            }
        }
        if (jmprel != 0 and pltrelsz != 0) {
            const jo = elfload.v2o(jmprel) orelse 0;
            var oo: u64 = 0;
            while (oo + 24 <= pltrelsz) : (oo += 24) {
                elfload.doReloc(elfload.elf[jo + oo ..]);
                nrel += 1;
            }
        }
        report.RF("relocs={d} type1={d} glob_dat={d} jump_slot={d} resolved={d} fail={d}\n", .{ nrel, elfload.n1, elfload.ngd, elfload.njs, elfload.nres, elfload.nfail });
        if (elfload.nfail != 0) {
            report.R("UNRESOLVED: ");
            report.R(elfload.failsText());
            report.R("\n");
        }

        var vok: c_int = 0;
        var vbad: c_int = 0;
        if (rela != 0 and relasz != 0) {
            const ro = elfload.v2o(rela) orelse 0;
            var oo: u64 = 0;
            while (oo + relaent <= relasz and (vok + vbad) < 30) : (oo += relaent) {
                const re = elfload.elf[ro + oo ..];
                if (@as(u32, @truncate(l.readU64(re[8..]))) != 8) continue;
                const r_off = l.readU64(re);
                const r_add: i64 = @bitCast(l.readU64(re[16..]));
                var g: u64 = 0;
                _ = copyOut(l.gta, l.BASE + r_off, std.mem.asBytes(&g));
                if (g == l.BASE +% @as(u64, @bitCast(r_add))) vok += 1 else vbad += 1;
            }
        }
        report.RF("verify_relative ok={d} bad={d}\n", .{ vok, vbad });

        var sig: [8]u8 = @splat(0);
        _ = copyOut(l.gta, l.BASE + l.g_ms_off, &sig);
        if (l.g_ms_off == 0x10) {
            const init_sig = [8]u8{ 0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56 };
            if (!std.mem.eql(u8, &sig, &init_sig)) {
                report.RF("_init SIG MISMATCH {x:0>2}{x:0>2}{x:0>2}{x:0>2} -> abort fire\n", .{ sig[0], sig[1], sig[2], sig[3] });
                disarmGot(l.gta, real_submit);
                notify.toast("GTA6 loader: _init signature mismatch");
                return;
            }
            report.R("MAP DONE, _init sig ok\n");
        } else {
            report.RF("MAP DONE, entry=module_start@0x{x} sig {x:0>2}{x:0>2}{x:0>2}{x:0>2}\n", .{ l.g_ms_off, sig[0], sig[1], sig[2], sig[3] });
        }
    }

    if (elfload.nfail != 0) {
        report.RF("WARN: {d} imports sin resolver (inerte si no hay acceso rip-rel al slot)\n", .{elfload.nfail});
    }

    {
        var two: u8 = 2;
        _ = copyIn(l.gta, std.mem.asBytes(&two), l.ST_STATE);
    }
    report.R("STATE=2 (READY). esperando module_start automatico...\n");
    notify.toast("GTA6 loader: READY (STATE=2)");

    var final_state: c_int = 2;
    var fire: u64 = 0;
    var w2: usize = 0;
    while (w2 < 800) : (w2 += 1) {
        var s: u8 = 0;
        _ = copyOut(l.gta, l.ST_STATE, std.mem.asBytes(&s));
        final_state = s;
        _ = copyOut(l.gta, l.ST_FIRE, std.mem.asBytes(&fire));
        if (s == 4) break;
        _ = l.sceKernelUsleep(25_000);
    }

    var mmret: u64 = 0;
    var rv: u64 = 0;
    _ = copyOut(l.gta, l.ST_MMRET, std.mem.asBytes(&mmret));
    _ = copyOut(l.gta, l.ST_RV, std.mem.asBytes(&rv));
    var gotnow: u64 = 0;
    _ = copyOut(l.gta, l.GOTP, std.mem.asBytes(&gotnow));
    report.RF("FINAL STATE={d} fires={d} MM_RET=0x{x} RV=0x{x} GOT=0x{x}(real=0x{x})\n", .{ final_state, fire, mmret, rv, gotnow, real_submit });

    if (final_state == 4) {
        report.R("VERDICT: module_start RETURNED -> menú lanzado (revisa UI en pantalla)\n");
        notify.toast("GTA6 loader: module_start RETURNED");
    } else if (final_state == 3) {
        report.R("VERDICT: module_start ENTERED, no returned (bloqueado/dentro)\n");
        notify.toast("GTA6 loader: module_start ENTERED");
    } else {
        report.R("VERDICT: NO FIRE (submitFlip no procesó STATE=2 a tiempo)\n");
        notify.toast("GTA6 loader: module_start NOT FIRED");
    }
}

pub export fn main() c_int {
    report.report_reset();
    run();
    report.R("end\n");
    report.report_flush();
    return 0;
}
