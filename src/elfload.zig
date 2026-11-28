const std = @import("std");
const c = @import("c");
const l = @import("loader.zig");
const report = @import("report.zig");
const self2elf = @import("self2elf.zig");

pub const Error = error{ OpenFailed, SelfConvert, BadElf };

pub var elf: [l.ELF_CAP]u8 = undefined;
var self_elf: [l.ELF_CAP]u8 = undefined;
var elf_sz: usize = 0;

pub var Loff: [16]u64 = @splat(0);
pub var Lva: [16]u64 = @splat(0);
pub var Lfs: [16]u64 = @splat(0);
pub var nload: usize = 0;

pub var sym_o: u64 = 0;
pub var str_o: u64 = 0;
pub var n1: c_int = 0;
pub var ngd: c_int = 0;
pub var njs: c_int = 0;
pub var nres: c_int = 0;
pub var nfail: c_int = 0;

var fails: [1024]u8 = @splat(0);
var fails_len: usize = 0;

var handles: [16]u32 = @splat(0);
var nhandles: usize = 0;

const Cache = struct { key: [64]u8 = @splat(0), addr: u64 = 0 };
var cache: [200]Cache = undefined;
var ncache: usize = 0;

pub fn failsText() []const u8 {
    return fails[0..fails_len];
}

pub fn v2o(v: u64) ?u64 {
    for (0..nload) |i| {
        if (v >= Lva[i] and v < Lva[i] + Lfs[i])
            return Loff[i] + (v - Lva[i]);
    }
    return null;
}

pub fn symOffset(name: [*:0]const u8) ?u64 {
    const shoff = l.readU64(elf[0x28..]);
    const shent = l.readU16(elf[0x3a..]);
    const shnum = l.readU16(elf[0x3c..]);
    var i: usize = 0;
    while (i < shnum) : (i += 1) {
        const sh = elf[shoff + @as(u64, @intCast(i)) * shent ..];
        if (l.readU32(sh[4..]) != 2) continue;
        const off = l.readU64(sh[0x18..]);
        const sz = l.readU64(sh[0x20..]);
        const link = l.readU32(sh[0x28..]);
        var ent = l.readU64(sh[0x38..]);
        if (ent == 0) ent = 24;
        const ssh = elf[shoff + @as(u64, link) * shent ..];
        const stroff = l.readU64(ssh[0x18..]);
        var o: u64 = 0;
        while (o + ent <= sz) : (o += ent) {
            const se = elf[off + o ..];
            const nm: [*:0]const u8 = @ptrCast(elf[stroff + l.readU32(se) ..].ptr);
            if (std.mem.eql(u8, std.mem.span(nm), std.mem.span(name))) return l.readU64(se[8..]);
        }
        return null;
    }
    return null;
}

pub fn addHandle(nm: [*:0]const u8) void {
    var h: u32 = 0;
    if (c.kernel_dynlib_handle(l.gta, nm, &h) == 0 and h != 0 and nhandles < 16) {
        handles[nhandles] = h;
        nhandles += 1;
    }
}

pub fn addNeededHandle(nm: [*:0]const u8) void {
    var prx: [64]u8 = @splat(0);
    var sprx: [64]u8 = @splat(0);
    copyCStr(&prx, nm);
    copyCStr(&sprx, nm);

    var p: usize = 0;
    while (sprx[p] != 0) : (p += 1) {
        if (p + 4 <= sprx.len and std.mem.eql(u8, sprx[p..][0..4], ".prx")) {
            @memcpy(sprx[p..][0..5], ".sprx");
            break;
        }
    }

    const before = nhandles;
    if (std.mem.eql(u8, std.mem.span(nm), "libc.prx")) addHandle("libSceLibcInternal.sprx");
    addHandle(@ptrCast(&sprx));
    if (nhandles == before) addHandle(@ptrCast(&prx));
}

fn copyCStr(dst: *[64]u8, src: [*:0]const u8) void {
    const n = @min(std.mem.len(src), 63);
    @memset(dst, 0);
    @memcpy(dst[0..n], src[0..n]);
    dst[63] = 0;
}

pub fn handleCount() usize {
    return nhandles;
}

fn resolveSym(nm: [*:0]const u8, idx: c_int) u64 {
    const name = std.mem.span(nm);
    for (cache[0..ncache]) |*e| {
        if (std.mem.eql(u8, std.mem.sliceTo(e.key[0..], 0), name)) return e.addr;
    }

    var order: [16]c_int = @splat(0);
    var n: usize = 0;
    if (idx >= 0 and @as(usize, @intCast(idx)) < nhandles) {
        order[n] = idx;
        n += 1;
    }
    for (0..nhandles) |q| {
        if (@as(c_int, @intCast(q)) != idx) {
            order[n] = @intCast(q);
            n += 1;
        }
    }

    var out: u64 = 0;
    for (order[0..n]) |h| {
        if (out != 0) break;
        const a = c.kernel_dynlib_dlsym(l.gta, handles[@intCast(h)], nm);
        if (a != 0) out = @bitCast(a);
    }
    if (out == 0) {
        var nid: [12]u8 = @splat(0);
        var k: usize = 0;
        while (k < 11 and nm[k] != 0) : (k += 1) nid[k] = nm[k];
        nid[k] = 0;
        for (order[0..n]) |h| {
            if (out != 0) break;
            const a = c.kernel_dynlib_resolve(l.gta, handles[@intCast(h)], @ptrCast(&nid));
            if (a != 0) out = @bitCast(a);
        }
    }

    if (ncache < cache.len) {
        copyCStr(&cache[ncache].key, nm);
        cache[ncache].addr = out;
        ncache += 1;
    }
    return out;
}

fn addFail(nm: [*:0]const u8) void {
    if (fails_len >= 900) return;
    const take = @min(std.mem.len(nm), @min(40, fails.len - 1 - fails_len));
    @memcpy(fails[fails_len..][0..take], nm[0..take]);
    fails_len += take;
    if (fails_len < fails.len - 1) {
        fails[fails_len] = ' ';
        fails_len += 1;
    }
    fails[fails_len] = 0;
}

pub fn doReloc(re: []const u8) void {
    const r_off = l.readU64(re);
    const r_info = l.readU64(re[8..]);
    const r_add: i64 = @bitCast(l.readU64(re[16..]));
    const kind = @as(u32, @truncate(r_info));
    const si = @as(u32, @truncate(r_info >> 32));
    var val: u64 = 0;

    switch (kind) {
        8 => val = l.BASE +% @as(u64, @bitCast(r_add)),
        1, 6, 7 => {
            const se = elf[sym_o + @as(u64, si) * 24 ..];
            const nm: [*:0]const u8 = @ptrCast(elf[str_o + l.readU32(se) ..].ptr);

            var idx: c_int = -1;
            if (nm[11] == '#' and nm[13] == '#') {
                const y = nm[14];
                if (y >= 'B' and y <= 'Z') idx = @as(c_int, y - 'A') - 1;
            }
            switch (kind) {
                1 => n1 += 1,
                6 => ngd += 1,
                else => njs += 1,
            }

            val = resolveSym(nm, idx);
            if (val != 0) {
                nres += 1;
            } else {
                nfail += 1;
                addFail(nm);
            }
        },
        else => return,
    }

    _ = c.kernel_proc_copyin(l.gta, &val, @intCast(l.BASE + r_off), 8);
}

pub fn menuLeftover(pid: c_int) bool {
    const phoff = l.readU64(elf[0x20..]);
    const phent = l.readU16(elf[0x36..]);
    const phnum = l.readU16(elf[0x38..]);
    var i: usize = 0;
    while (i < phnum) : (i += 1) {
        const ph = elf[phoff + @as(u64, @intCast(i)) * phent ..];
        if (l.readU32(ph) != 1) continue;
        const off = l.readU64(ph[8..]);
        const va = l.readU64(ph[0x10..]);
        const fs = l.readU64(ph[0x20..]);
        if (va <= 0x10 and 0x10 < va + fs) {
            const expected = elf[off + (0x10 - va) ..];
            var live: [8]u8 = @splat(0);
            _ = c.kernel_proc_copyout(pid, @intCast(l.BASE + 0x10), &live, 8);
            return std.mem.eql(u8, live[0..8], expected[0..8]);
        }
    }
    return false;
}

pub fn loadElf() Error!void {
    const paths = [_][*:0]const u8{
        "/data/GTA6Menu/menu_fp.elf",
        "/data/GTA6Menu/GTA6Menu.elf",
        "/data/GTA6Menu/GTA6Menu.prx",
        "/data/GTA6Menu.elf",
        "/data/GTA6Menu.prx",
    };

    var used: [*:0]const u8 = undefined;
    var file: ?*c.FILE = null;
    for (paths) |p| {
        file = c.fopen(p, "rb");
        if (file != null) {
            used = p;
            break;
        }
    }
    const f = file orelse return error.OpenFailed;
    defer _ = c.fclose(f);

    elf_sz = c.fread(&elf, 1, elf.len, f);
    report.RF("elf={s} size={d}\n", .{ std.mem.span(used), elf_sz });

    if (self2elf.isSelf(elf[0..elf_sz])) {
        const converted = self2elf.toElf(elf[0..elf_sz], self_elf[0..]);
        report.RF("self2elf: prx SELF -> ELF {d} -> {d}\n", .{ elf_sz, converted catch 0 });
        const ns = converted catch return error.SelfConvert;
        @memcpy(elf[0..ns], self_elf[0..ns]);
        elf_sz = ns;
    }
    if (elf_sz < 64 or !std.mem.eql(u8, elf[0..4], "\x7fELF")) return error.BadElf;
}
