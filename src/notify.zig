const std = @import("std");
const c = @import("c");

comptime {
    if (@sizeOf(c.notify_request_t) != 3120) @compileError("notify request ABI changed");
}

/// Fires a system toast. The message is truncated to fit the request buffer.
pub fn toast(msg: []const u8) void {
    var req: c.notify_request_t = std.mem.zeroes(c.notify_request_t);
    const n = @min(msg.len, req.message.len - 1);
    @memcpy(req.message[0..n], msg[0..n]);
    req.message[n] = 0;
    _ = c.sceKernelSendNotificationRequest(0, &req, @sizeOf(c.notify_request_t), 0);
}
