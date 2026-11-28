const std = @import("std");

/// Builds the in-process payload loader as a PS5 ELF payload.
///
/// The Zig sources are compiled to a single position-independent object for
/// x86_64-freestanding-none (znver2, the PS5 CPU), then linked by the
/// ps5-payload-sdk C driver, which supplies crt1.o, the libc and the
/// libkernel stubs. This mirrors how HugoStore's console objects are built.
pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.znver2 },
    });
    const optimize = b.option(std.lang.Optimize, "optimize", "Optimization mode") orelse .fast;

    const sdk = b.option([]const u8, "sdk", "ps5-payload-sdk root") orelse
        (b.graph.environ_map.get("PS5_PAYLOAD_SDK") orelse
            @panic("set PS5_PAYLOAD_SDK or pass -Dsdk=<path>"));
    const sdk_inc = b.pathJoin(&.{ sdk, "target/include" });
    const cc = b.pathJoin(&.{ sdk, "bin/prospero-clang" });

    // C bindings (stdio, string, dirent, statvfs, ps5/kernel.h). Zig 0.17
    // removed @cImport; translate-c is the supported replacement.
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    tc.addIncludePath(.{ .cwd_relative = sdk_inc });

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
        .stack_protector = false,
        .stack_check = false,
        .single_threaded = true,
        .strip = true,
        .imports = &.{.{ .name = "c", .module = tc.createModule() }},
    });

    const obj = b.addObject(.{ .name = "gta6elfloader", .root_module = root });

    const out_name = "GTA6ElfLoader.elf";
    const link = b.addSystemCommand(&.{ cc, "-O2", "-o" });
    const elf = link.addOutputFileArg(out_name);
    link.addFileArg(obj.getEmittedBin());
    link.addArg("-lkernel");
    link.addArg("-Wl,--build-id=sha1");

    const install = b.addInstallFile(elf, b.fmt("bin/{s}", .{out_name}));
    b.getInstallStep().dependOn(&install.step);
}
