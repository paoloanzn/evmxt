const std = @import("std");

// The kernel C sources still being compiled while they are ported to Zig.
const kernel_c_sources = [_][]const u8{
    "main.c",
    "abi.c",
    "lua_abi.c",
    "rpc.c",
    "hex.c",
    "eip_1559_tx.c",
    "rlp.c",
    "eth_crypto.c",
    "selector.c",
    "runtime.c",
    "operations.c",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lua = buildLua(b, target, optimize);
    const secp256k1 = buildSecp256k1(b, target, optimize);

    const exe = b.addExecutable(.{
        .name = "evmxt",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addCSourceFiles(.{
        .root = b.path("kernel"),
        .files = &kernel_c_sources,
        .flags = &.{"-std=gnu11"},
    });
    exe.root_module.addIncludePath(b.path("kernel"));
    exe.root_module.linkLibrary(lua);
    exe.root_module.linkLibrary(secp256k1);
    exe.root_module.linkSystemLibrary("libcurl", .{});
    exe.root_module.linkSystemLibrary("libcjson", .{});
    exe.root_module.linkSystemLibrary("libcrypto", .{});
    b.installArtifact(exe);
}

// Static Lua library with the stock POSIX configuration (dlopen lets
// program.lua require the native bindings).
fn buildLua(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const src = b.dependency("lua", .{}).path("src");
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
            "lapi.c",    "lcode.c",   "lctype.c",   "ldebug.c",  "ldo.c",
            "ldump.c",   "lfunc.c",   "lgc.c",      "llex.c",    "lmem.c",
            "lobject.c", "lopcodes.c", "lparser.c", "lstate.c",  "lstring.c",
            "ltable.c",  "ltm.c",     "lundump.c",  "lvm.c",     "lzio.c",
            "lauxlib.c", "lbaselib.c", "lcorolib.c", "ldblib.c", "liolib.c",
            "lmathlib.c", "loadlib.c", "loslib.c",  "lstrlib.c", "ltablib.c",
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
