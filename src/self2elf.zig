const std = @import("std");
const l = @import("loader.zig");

pub const Error = error{ NoElfHeader, TooLarge, NothingCopied };

/// Fake-signed SELF: 0x1D3D154F, unencrypted/uncompressed. ELF header+phdrs
/// stored verbatim in the SELF; each PT_LOAD verbatim in a 0x20 block,
/// matched by len == p_filesz.
pub fn isSelf(p: []const u8) bool {
    return p.len >= 4 and p[0] == 0x4f and p[1] == 0x15 and p[2] == 0x3d and p[3] == 0x1d;
}

fn isElfHeaderAt(p: []const u8, i: usize) bool {
    return p[i] == 0x7f and p[i + 1] == 'E' and p[i + 2] == 'L' and p[i + 3] == 'F' and
        p[i + 4] == 2 and p[i + 5] == 1;
}

pub fn toElf(p: []const u8, out: []u8) Error!usize {
    var eh: usize = 0;
    var i: usize = 0;
    while (i + 64 <= p.len) : (i += 1) {
        if (!isElfHeaderAt(p, i)) continue;
        const pho = l.readU64(p[i + 0x20 ..]);
        const phe = l.readU16(p[i + 0x36 ..]);
        const phn = l.readU16(p[i + 0x38 ..]);
        const fits = @as(u64, @intCast(i)) + pho + @as(u64, phn) * phe <= @as(u64, @intCast(p.len));
        if (phe >= 56 and phn >= 1 and phn <= 64 and fits) {
            eh = i;
            break;
        }
    }
    if (eh == 0) return error.NoElfHeader;

    const phoff = l.readU64(p[eh + 0x20 ..]);
    const phent = l.readU16(p[eh + 0x36 ..]);
    const phnum = l.readU16(p[eh + 0x38 ..]);
    const hdr_end = @as(usize, @intCast(phoff)) + @as(usize, phnum) * phent;
    if (hdr_end > out.len) return error.TooLarge;

    var outlen = hdr_end;
    var j: usize = 0;
    while (j < phnum) : (j += 1) {
        const ph = p[eh + @as(usize, @intCast(phoff)) + j * phent ..];
        if (l.readU32(ph) != 1) continue;
        const end = @as(usize, @intCast(l.readU64(ph[0x08..]))) + @as(usize, @intCast(l.readU64(ph[0x20..])));
        if (end > outlen) outlen = end;
    }
    if (outlen > out.len) return error.TooLarge;

    @memset(out[0..outlen], 0);
    @memcpy(out[0..hdr_end], p[eh..][0..hdr_end]);

    var nb: usize = if (eh >= 0x20) (eh - 0x20) / 0x20 else 0;
    if (nb > 128) nb = 128;
    var used: [128]bool = @splat(false);
    var copied: usize = 0;

    j = 0;
    while (j < phnum) : (j += 1) {
        const ph = p[eh + @as(usize, @intCast(phoff)) + j * phent ..];
        if (l.readU32(ph) != 1) continue;
        const poff = l.readU64(ph[0x08..]);
        const fsz = l.readU64(ph[0x20..]);
        if (fsz == 0) {
            copied += 1;
            continue;
        }
        var b: usize = 0;
        while (b < nb) : (b += 1) {
            if (used[b]) continue;
            const blk = p[0x20 + b * 0x20 ..];
            const boff = l.readU64(blk[0x08..]);
            const blen = l.readU64(blk[0x10..]);
            const ulen = l.readU64(blk[0x18..]);
            if (blen == fsz and ulen == blen and boff + blen <= @as(u64, @intCast(p.len))) {
                @memcpy(out[@intCast(poff)..][0..@intCast(fsz)], p[@intCast(boff)..][0..@intCast(fsz)]);
                used[b] = true;
                copied += 1;
                break;
            }
        }
    }
    return if (copied != 0) outlen else error.NothingCopied;
}
