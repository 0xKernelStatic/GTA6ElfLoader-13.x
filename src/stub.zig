const std = @import("std");
const l = @import("loader.zig");

const Lbl = enum { do_mmap, do_fire, fwd, skip };
const Patch = struct { pos: usize, target: Lbl };

pub var sb: [600]u8 = undefined;
var sn: usize = 0;
var patches: [16]Patch = undefined;
var np: usize = 0;
var labels: [@as(usize, @backingInt(Lbl.skip)) + 1]usize = @splat(0);

comptime {
    if (sb.len < 512) @compileError("stub buffer too small");
}

fn emit(b: u8) void {
    sb[sn] = b;
    sn += 1;
}

fn emit32(v: u32) void {
    std.mem.writeInt(u32, sb[sn..][0..4], v, .little);
    sn += 4;
}

fn emit64(v: u64) void {
    std.mem.writeInt(u64, sb[sn..][0..8], v, .little);
    sn += 8;
}

fn addPatch(target: Lbl) void {
    patches[np] = .{ .pos = sn, .target = target };
    np += 1;
    emit32(0);
}

fn jumpTo(target: Lbl) void {
    emit(0xE9);
    addPatch(target);
}

fn branchTo(opcode: u8, target: Lbl) void {
    emit(0x0F);
    emit(opcode);
    addPatch(target);
}

fn patch(pos: usize, target: usize) void {
    const rel: u32 = @truncate(target -% (pos + 4));
    std.mem.writeInt(u32, sb[pos..][0..4], rel, .little);
}

/// Builds the per-frame stub in machine code at run time.
pub fn buildStub(mmapfn: u64, real_submit: u64) []const u8 {
    sn = 0;
    np = 0;

    emit(0x57);
    emit(0x56);
    emit(0x52);
    emit(0x51);
    emit(0x41);
    emit(0x50);
    emit(0x41);
    emit(0x51); // push rdi,rsi,rdx,rcx,r8,r9
    emit(0x48);
    emit(0x83);
    emit(0xEC);
    emit(0x08); // sub rsp,8

    emit(0x48);
    emit(0xB8);
    emit64(l.ST_STATE); // rax = &STATE
    emit(0x0F);
    emit(0xB6);
    emit(0x00); // movzx eax,[rax]
    emit(0x83);
    emit(0xF8);
    emit(0x00); // cmp eax,0
    branchTo(0x84, .do_mmap); // je do_mmap
    emit(0x83);
    emit(0xF8);
    emit(0x02); // cmp eax,2
    branchTo(0x84, .do_fire); // je do_fire
    jumpTo(.fwd); // jmp fwd

    labels[@backingInt(Lbl.do_mmap)] = sn;
    emit(0x48);
    emit(0xB9);
    emit64(l.ST_STATE);
    emit(0xC6);
    emit(0x01);
    emit(0x05); // [STATE]=5
    emit(0x48);
    emit(0xBF);
    emit64(l.BASE); // rdi=BASE
    emit(0x48);
    emit(0xBE);
    emit64(l.SPAN); // rsi=SPAN
    emit(0xBA);
    emit32(7); // edx=RWX
    emit(0xB9);
    emit32(0x1012); // ecx=MAP_FIXED|ANON|PRIV
    emit(0x41);
    emit(0xB8);
    emit32(0xffffffff); // r8d=-1
    emit(0x45);
    emit(0x31);
    emit(0xC9); // xor r9d,r9d
    emit(0x48);
    emit(0xB8);
    emit64(mmapfn);
    emit(0xFF);
    emit(0xD0); // call mmap
    emit(0x48);
    emit(0xB9);
    emit64(l.ST_MMRET);
    emit(0x48);
    emit(0x89);
    emit(0x01); // [MMRET]=rax
    emit(0x48);
    emit(0xB9);
    emit64(l.ST_STATE);
    emit(0xC6);
    emit(0x01);
    emit(0x01); // [STATE]=1
    jumpTo(.fwd); // jmp fwd

    labels[@backingInt(Lbl.do_fire)] = sn;
    emit(0x48);
    emit(0xB9);
    emit64(l.ST_STATE);
    emit(0xC6);
    emit(0x01);
    emit(0x03); // [STATE]=3
    emit(0x48);
    emit(0xB9);
    emit64(l.ST_FIRE);
    emit(0x48);
    emit(0xFF);
    emit(0x01); // inc qword[FIRE]

    emit(0x48);
    emit(0xB8);
    emit64(l.GOTP); // rax=&GOT
    emit(0x48);
    emit(0x81);
    emit(0x38);
    emit32(@truncate(l.CA)); // cmp qword[rax],CA
    branchTo(0x85, .skip); // jne skip
    emit(0x48);
    emit(0xB9);
    emit64(real_submit);
    emit(0x48);
    emit(0x89);
    emit(0x08); // [rax]=real
    labels[@backingInt(Lbl.skip)] = sn;

    emit(0x31);
    emit(0xFF);
    emit(0x31);
    emit(0xF6);
    emit(0x31);
    emit(0xD2); // xor edi,esi,edx (rdx=0)
    emit(0x48);
    emit(0xB8);
    emit64(l.BASE + l.g_ms_off);
    emit(0xFF);
    emit(0xD0); // call entry
    emit(0x48);
    emit(0xB9);
    emit64(l.ST_RV);
    emit(0x48);
    emit(0x89);
    emit(0x01); // [RV]=rax
    emit(0x48);
    emit(0xB9);
    emit64(l.ST_STATE);
    emit(0xC6);
    emit(0x01);
    emit(0x04); // [STATE]=4

    labels[@backingInt(Lbl.fwd)] = sn;
    emit(0x48);
    emit(0x83);
    emit(0xC4);
    emit(0x08); // add rsp,8
    emit(0x41);
    emit(0x59);
    emit(0x41);
    emit(0x58);
    emit(0x59);
    emit(0x5A);
    emit(0x5E);
    emit(0x5F); // pop r9,r8,rcx,rdx,rsi,rdi
    emit(0x48);
    emit(0xB8);
    emit64(real_submit);
    emit(0xFF);
    emit(0xE0); // jmp real

    for (patches[0..np]) |p| patch(p.pos, labels[@backingInt(p.target)]);
    return sb[0..sn];
}
