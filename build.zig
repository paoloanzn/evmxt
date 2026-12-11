const std = @import("std");

// The C declarations the Zig kernel uses, translated into the `c` module.
const c_header =
    \\#include <lua.h>
    \\#include <lualib.h>
    \\#include <lauxlib.h>
    \\#include <secp256k1.h>
    \\#include <secp256k1_preallocated.h>
    \\#include <secp256k1_recovery.h>
    \\
;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lua_src = b.dependency("lua", .{}).path("src");
    const lua = buildLua(b, lua_src, target, optimize);
    const secp256k1_dep = b.dependency("secp256k1", .{});
    const secp256k1 = buildSecp256k1(b, secp256k1_dep, target, optimize);

    const c = cModule(b, target, optimize, lua_src, secp256k1_dep);

    // The kernel: evmxt itself. Extensions load into it and call its Lua, so
    // it exports the Lua API.
    const kernel = kernelModule(b, target, optimize, c);
    kernel.linkLibrary(lua);
    kernel.linkLibrary(secp256k1);
    const exe = b.addExecutable(.{ .name = "evmxt", .root_module = kernel });
    exe.rdynamic = true;
    b.installArtifact(exe);

    // Lua's copy of the operation table, kept in the source tree for Lua to
    // require. kernel/protocol.zig writes it from the Machine, on the host;
    // CI fails if the committed copy is out of date.
    const protocol = b.addExecutable(.{ .name = "protocol", .root_module = b.createModule(.{
        .root_source_file = b.path("kernel/protocol.zig"),
        .target = b.graph.host,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = cModule(b, b.graph.host, .Debug, lua_src, secp256k1_dep) }},
    }) });
    const update_protocol = b.addUpdateSourceFiles();
    update_protocol.addCopyFileToSource(b.addRunArtifact(protocol).captureStdOut(.{}), "lua-lib/protocol.lua");
    b.getInstallStep().dependOn(&update_protocol.step);

    // lua-lib/extensions/extensions.so, beside the Lua that loads it. It uses
    // the kernel's code but leaves Lua's symbols for evmxt to provide.
    const extensions = extensionsModule(b, target, optimize, c, secp256k1);
    const library = b.addLibrary(.{ .name = "extensions", .linkage = .dynamic, .root_module = extensions });
    library.linker_allow_shlib_undefined = true;
    const update_extensions = b.addUpdateSourceFiles();
    update_extensions.addCopyFileToSource(library.getEmittedBin(), "lua-lib/extensions/extensions.so");
    b.getInstallStep().dependOn(&update_extensions.step);

    // Test names start with what they cover, so a prefix such as "encode:" or
    // "Secp256k1:" selects that code's tests.
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name contains this text") orelse &.{};
    const test_step = b.step("test", "Run the kernel and extension unit tests");
    const kernel_tests = b.addTest(.{ .root_module = kernel, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(kernel_tests).step);
    // Extension tests run without evmxt, so they link their own Lua.
    const extension_tests_module = extensionsModule(b, target, optimize, c, secp256k1);
    extension_tests_module.linkLibrary(lua);
    const extension_tests = b.addTest(.{ .name = "extensions-test", .root_module = extension_tests_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(extension_tests).step);
}

fn cModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, lua_src: std.Build.LazyPath, secp256k1: *std.Build.Dependency) *std.Build.Module {
    const translate_c = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("c.h", c_header),
        .target = target,
        .optimize = optimize,
    });
    translate_c.addIncludePath(lua_src);
    translate_c.addIncludePath(secp256k1.path("include"));
    return translate_c.createModule();
}

fn kernelModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, c: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("kernel/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c }},
    });
}

fn extensionsModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, c: *std.Build.Module, secp256k1: *std.Build.Step.Compile) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("lua-lib/extensions/extensions.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = true,
        .imports = &.{
            .{ .name = "c", .module = c },
            // Its own instance, without Lua: the library must not link Lua.
            .{ .name = "kernel", .module = kernelModule(b, target, optimize, c) },
        },
    });
    module.linkLibrary(secp256k1);
    // The keychains of wallet.zig.
    switch (target.result.os.tag) {
        .macos => {
            module.linkFramework("Security", .{});
            module.linkFramework("CoreFoundation", .{});
        },
        .linux => module.linkSystemLibrary("secret-1", .{}),
        else => {},
    }
    return module;
}

// Static Lua library with the stock POSIX configuration (dlopen lets Lua code
// load lua-lib/extensions).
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

// Static secp256k1 with the recovery module and the upstream default tables,
// position independent so that the extensions library can link it too.
fn buildSecp256k1(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "secp256k1",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .pic = true,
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
