const std = @import("std");
const c = @import("c");

var rep: [20000]u8 = undefined;
var rl: usize = 0;

pub fn R(s: []const u8) void {
    const n = s.len;
    if (rl + n < rep.len - 1) {
        @memcpy(rep[rl..][0..n], s);
        rl += n;
        rep[rl] = 0;
    }
}

pub fn RF(comptime fmt: []const u8, args: anytype) void {
    var b: [512]u8 = undefined;
    const s = std.mem.print(&b, fmt, args) catch b[0..0];
    R(s);
}

pub fn report_reset() void {
    rl = 0;
    rep[0] = 0;
}

pub fn report_flush() void {
    _ = c.write(1, &rep, rl);
    const o = c.fopen("/data/gta6elfloader.txt", "w");
    if (o != null) {
        _ = c.fputs(@ptrCast(&rep), o);
        _ = c.fclose(o);
    }
}
