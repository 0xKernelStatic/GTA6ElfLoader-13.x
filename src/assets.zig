const std = @import("std");
const c = @import("c");
const report = @import("report.zig");

const STAGE_ASSETS = [_][*:0]const u8{
    "/data/GTA6Menu/ui_assets.bin",
    "/data/ui_assets.bin",
};

const CopyError = error{ OpenFailed, WriteFailed, IoError };
const Ids = struct { dev: u64, ino: u64 };

fn errno() c_int {
    return c.__error().*;
}

fn copyErrorRc(err: CopyError) c_int {
    return switch (err) {
        error.IoError => -c.EIO,
        else => -errno(),
    };
}

fn fileSize(p: [*:0]const u8) ?u64 {
    const f = c.fopen(p, "rb") orelse return null;
    defer _ = c.fclose(f);
    if (c.fseek(f, 0, 2) != 0) return null; // SEEK_END
    const n = c.ftell(f);
    if (n < 0) return null;
    return @intCast(n);
}

fn isDir(p: [*:0]const u8) bool {
    const d = c.opendir(p) orelse return false;
    _ = c.closedir(d);
    return true;
}

fn statIds(p: [*:0]const u8) ?Ids {
    var buf: [256]u8 align(16) = undefined;
    const sp: *c.struct_stat = @ptrCast(&buf);
    if (c.stat(p, sp) != 0) return null;
    return .{
        .dev = std.mem.readInt(u64, buf[0..8], .little),
        .ino = std.mem.readInt(u64, buf[8..16], .little),
    };
}

fn sameInode(a: [*:0]const u8, b: [*:0]const u8) bool {
    const x = statIds(a) orelse return false;
    const y = statIds(b) orelse return false;
    return x.dev == y.dev and x.ino == y.ino;
}

fn copyFile(src: [*:0]const u8, dst: [*:0]const u8) CopyError!void {
    if (std.mem.eql(u8, std.mem.span(src), std.mem.span(dst))) return;
    if (sameInode(src, dst)) return;

    const in = c.fopen(src, "rb") orelse return error.OpenFailed;
    defer _ = c.fclose(in);

    _ = c.unlink(dst);
    const out = c.fopen(dst, "wb") orelse return error.OpenFailed;
    defer _ = c.fclose(out);

    var buf: [65536]u8 = undefined;
    while (true) {
        const r = c.fread(&buf, 1, buf.len, in);
        if (r == 0) break;
        if (c.fwrite(&buf, 1, r, out) != r) return error.WriteFailed;
    }
    if (c.ferror(in) != 0) return error.IoError;
}

fn placeIntoSandboxes(src: [*:0]const u8) void {
    const src_s = std.mem.span(src);
    const base_name = if (std.mem.lastIndexOfScalar(u8, src_s, '/')) |i| src_s[i + 1 ..] else src_s;

    const d = c.opendir("/mnt/sandbox") orelse {
        report.RF("sandbox: opendir /mnt/sandbox fail errno={d}\n", .{errno()});
        return;
    };
    defer _ = c.closedir(d);

    var nroots: c_int = 0;
    var nhard: c_int = 0;
    var ncopy: c_int = 0;
    var nfail: c_int = 0;

    while (true) {
        const e = c.readdir(d);
        if (e == null) break;
        const de = e[0];
        if (!std.mem.eql(u8, de.d_name[0..9], "PPSA38500")) continue;

        const namelen = std.mem.indexOfScalar(u8, &de.d_name, 0) orelse de.d_name.len;
        const name = de.d_name[0..namelen];

        var root_buf: [256]u8 = undefined;
        const root = std.mem.printSentinel(&root_buf, "/mnt/sandbox/{s}", .{name}, 0) catch continue;
        if (!isDir(root.ptr)) continue;
        nroots += 1;

        var dir_buf: [512]u8 = undefined;
        const dir = std.mem.printSentinel(&dir_buf, "{s}/data", .{root}, 0) catch continue;
        if (!isDir(dir.ptr)) _ = c.mkdir(dir.ptr, 0o777);

        var sub_buf: [512]u8 = undefined;
        const sub = std.mem.printSentinel(&sub_buf, "{s}/GTA6Menu", .{dir}, 0) catch continue;
        _ = c.mkdir(sub.ptr, 0o777);

        var dst_buf: [640]u8 = undefined;
        const dst = std.mem.printSentinel(&dst_buf, "{s}/{s}", .{ sub, base_name }, 0) catch continue;

        if (sameInode(src, dst.ptr)) {
            report.RF("  root {s}: dst==src (bind), skip\n", .{name});
            continue;
        }

        var vf: c.struct_statvfs = undefined;
        const freeb: i64 = if (c.statvfs(dir.ptr, &vf) == 0)
            @bitCast(vf.f_bavail * vf.f_frsize)
        else
            -1;
        const need: u64 = fileSize(src) orelse 0;
        _ = c.unlink(dst.ptr);

        if (c.link(src, dst.ptr) == 0) {
            nhard += 1;
            report.RF("  root {s}: hardlink ok\n", .{name});
            continue;
        }

        copyFile(src, dst.ptr) catch |err| {
            nfail += 1;
            report.RF("  root {s}: copy FAIL rc={d} errno={d} free={d} need={d}\n", .{ name, copyErrorRc(err), errno(), freeb, need });
            continue;
        };
        ncopy += 1;
        report.RF("  root {s}: copy ok ({d} B)\n", .{ name, fileSize(dst.ptr) orelse 0 });
    }
    report.RF("place {s}: roots={d} hardlink={d} copy={d} fail={d}\n", .{ base_name, nroots, nhard, ncopy, nfail });
}

pub fn placeAllFiles() void {
    _ = c.mkdir("/data", 0o777);
    _ = c.mkdir("/data/GTA6Menu", 0o777);

    const present = fileSize("/data/GTA6Menu/ui_assets.bin") orelse 0;
    if (present > 0) {
        report.RF("place: ui_assets.bin ya presente en /data/GTA6Menu ({d} B), skip (bind /data)\n", .{present});
        return;
    }

    const src = for (STAGE_ASSETS) |p| {
        if ((fileSize(p) orelse 0) > 0) break p;
    } else null;
    if (src == null) {
        report.R("place: ui_assets.bin NO está en /data/GTA6Menu/ ni /data/ (sube por FTP)\n");
        return;
    }

    report.RF("place: src ui_assets.bin={s} size={d}\n", .{ std.mem.span(src.?), fileSize(src.?) orelse 0 });
    placeIntoSandboxes(src.?);

    if (statIds("/data/GTA6Menu/ui_assets.bin") == null) {
        var rc: c_int = 0;
        copyFile(src.?, "/data/GTA6Menu/ui_assets.bin") catch |err| {
            rc = copyErrorRc(err);
        };
        report.RF("place: global /data/GTA6Menu/ui_assets.bin rc={d}\n", .{rc});
    }
}
