const std = @import("std");

// The kernel C sources still being compiled while they are ported to Zig.
const kernel_c_sources = [_][]const u8{
    "abi.c",
    "lua_abi.c",
    "rpc.c",
    "hex.c",
    "eip_1559_tx.c",
    "rlp.c",
    "eth_crypto.c",
    "selector.c",
};

// The C declarations the Zig kernel uses, translated into the `c` module.
const c_header =
    \\#include <lua.h>
    \\#include <lualib.h>
    \\#include <lauxlib.h>
    \\#include "lua_abi.h"
    \\#include "eip_1559_tx.h"
    \\#include "eth_crypto.h"
    \\#include "rpc.h"
    \\
;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lua_src = b.dependency("lua", .{}).path("src");
    const lua = buildLua(b, lua_src, target, optimize);
    const secp256k1 = buildSecp256k1(b, target, optimize);

    const translate_c = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("c.h", c_header),
        .target = target,
        .optimize = optimize,
    });
    translate_c.addIncludePath(lua_src);
    translate_c.addIncludePath(b.path("kernel"));

    const kernel = b.createModule(.{
        .root_source_file = b.path("kernel/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = translate_c.createModule() }},
    });
    kernel.addCSourceFiles(.{
        .root = b.path("kernel"),
        .files = &kernel_c_sources,
        .flags = &.{"-std=gnu11"},
    });
    kernel.addIncludePath(b.path("kernel"));
    kernel.linkLibrary(lua);
    kernel.linkLibrary(secp256k1);
    kernel.linkSystemLibrary("libcurl", .{});
    kernel.linkSystemLibrary("libcjson", .{});
    kernel.linkSystemLibrary("libcrypto", .{});

    const exe = b.addExecutable(.{ .name = "evmxt", .root_module = kernel });
    b.installArtifact(exe);

    const tests = b.addRunArtifact(b.addTest(.{ .root_module = kernel }));
    b.step("test", "Run the kernel unit tests").dependOn(&tests.step);
}

// Static Lua library with the stock POSIX configuration (dlopen lets
// program.lua require the native bindings).
fn buildLua(b: *std.Build, src: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "lua",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const system: []const u8 = switch (target.result.os.tag) {
        .macos => "-DLUA_USE_MACOSX",
        else => "-DLUA_USE_LINUX",
    };
    lib.root_module.addCSourceFiles(.{
        .root = src,
        .files = &.{
            "lapi.c",     "lcode.c",    "lctype.c",   "ldebug.c",  "ldo.c",
            "ldump.c",    "lfunc.c",    "lgc.c",      "llex.c",    "lmem.c",
            "lobject.c",  "lopcodes.c", "lparser.c",  "lstate.c",  "lstring.c",
            "ltable.c",   "ltm.c",      "lundump.c",  "lvm.c",     "lzio.c",
            "lauxlib.c",  "lbaselib.c", "lcorolib.c", "ldblib.c",  "liolib.c",
            "lmathlib.c", "loadlib.c",  "loslib.c",   "lstrlib.c", "ltablib.c",
            "lutf8lib.c", "linit.c",
        },
        .flags = &.{ "-std=gnu99", system },
    });
    lib.installHeadersDirectory(src, "", .{
        .include_extensions = &.{ "lua.h", "luaconf.h", "lualib.h", "lauxlib.h" },
    });
    return lib;
}

// Static secp256k1 with the recovery module and the upstream default tables.
fn buildSecp256k1(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const dep = b.dependency("secp256k1", .{});
    const lib = b.addLibrary(.{
        .name = "secp256k1",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    lib.root_module.addCSourceFiles(.{
        .root = dep.path("src"),
        .files = &.{ "secp256k1.c", "precomputed_ecmult.c", "precomputed_ecmult_gen.c" },
        .flags = &.{"-std=c89"},
    });
    lib.root_module.addCMacro("ENABLE_MODULE_RECOVERY", "1");
    lib.root_module.addCMacro("ECMULT_WINDOW_SIZE", "15");
    lib.root_module.addCMacro("COMB_BLOCKS", "43");
    lib.root_module.addCMacro("COMB_TEETH", "6");
    if (target.result.cpu.arch == .x86_64) lib.root_module.addCMacro("USE_ASM_X86_64", "1");
    lib.root_module.addIncludePath(dep.path("include"));
    lib.installHeadersDirectory(dep.path("include"), "", .{});
    return lib;
}
