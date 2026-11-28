const std = @import("std");

/// Payload is mapped at BASE; SPAN must cover max vaddr+memsz across PT_LOADs
/// (including .bss).
pub const BASE: u64 = 0x1F0000000;
pub const SPAN: u64 = 0x200000;
pub const CA: u64 = 0xEBC7000; // code cave in eboot

// Trigger: per-frame hook on sceAgcDcbSetFlip (this build's GOT slot).
pub const TRIG_GOT_OFF: u64 = 0xA3EB6C0;
pub const TRIG_SYM: [*:0]const u8 = "sceAgcDcbSetFlip";
pub const TRIG_NAME: []const u8 = "sceAgcDcbSetFlip";
pub const TRIG_LIB: [*:0]const u8 = "libSceVideoOut.sprx";

pub const GOTP: u64 = 0x400000 + TRIG_GOT_OFF;
pub const ELF_CAP: usize = 600 * 1024;

pub const ST_STATE: u64 = CA + 0x800;
pub const ST_MMRET: u64 = CA + 0x808;
pub const ST_RV: u64 = CA + 0x810;
pub const ST_FIRE: u64 = CA + 0x818;

comptime {
    if (BASE % 0x1000 != 0 or SPAN % 0x1000 != 0 or CA % 0x1000 != 0)
        @compileError("mapping constants must be page aligned");
    if (GOTP <= 0x400000) @compileError("GOTP must sit past the image base");
}

pub var gta: c_int = 0;
pub var g_ms_off: u64 = 0x10;

pub extern fn sceKernelUsleep(us: c_uint) c_int;

pub fn readU64(s: []const u8) u64 {
    return std.mem.readInt(u64, s[0..8], .little);
}

pub fn readU32(s: []const u8) u32 {
    return std.mem.readInt(u32, s[0..4], .little);
}

pub fn readU16(s: []const u8) u16 {
    return std.mem.readInt(u16, s[0..2], .little);
}
