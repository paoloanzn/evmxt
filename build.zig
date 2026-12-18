const std = @import("std");

// The C declarations the Zig kernel uses, translated into the `c` module.
const c_header =
    \\#include <lua.h>
    \\#include <lualib.h>
    \\#include <lauxlib.h>
    \\#include <secp256k1.h>
    \\#include <secp256k1_preallocated.h>
    \\#include <secp256k1_recovery.h>
    \\#include <stb_truetype.h>
    \\
;

// stb_truetype's implementation. Its memory comes from the kernel's
// Scratch, through kernel/ui/Font.zig.
const stb_truetype_c =
    \\#include <stddef.h>
    \\void *stx_font_alloc(size_t size, void *userdata);
    \\#define STBTT_malloc(size, userdata) stx_font_alloc(size, userdata)
    \\#define STBTT_free(pointer, userdata) ((void)(pointer), (void)(userdata))
    \\#define STB_TRUETYPE_IMPLEMENTATION
    \\#include <stb_truetype.h>
    \\
;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lua_src = b.dependency("lua", .{}).path("src");
    const lua = buildLua(b, lua_src, target, optimize);
    const secp256k1_dep = b.dependency("secp256k1", .{});
    const secp256k1 = buildSecp256k1(b, secp256k1_dep, target, optimize);

    const deps: Deps = .{ .lua_src = lua_src, .secp256k1 = secp256k1_dep, .stb = b.dependency("stb", .{}), .sdl = b.dependency("sdl", .{}) };
    const c = cModule(b, target, optimize, deps);

    // The kernel: stx itself. Extensions load into it and call its Lua, so
    // it exports the Lua API.
    // Windows are drawn with SDL; `-Dui=headless` draws them nowhere and
    // prints each frame instead, for tests (see kernel/ui/Headless.zig).
    const ui_backend = b.option(UiBackend, "ui", "Where windows are drawn (default: sdl)") orelse .sdl;
    const kernel = kernelModule(b, target, optimize, c);
    kernel.linkLibrary(lua);
    kernel.linkLibrary(secp256k1);
    addUi(b, kernel, deps, ui_backend);
    if (ui_backend == .sdl) kernel.linkLibrary(buildSdl(b, deps.sdl, target, optimize));
    const exe = b.addExecutable(.{ .name = "stx", .root_module = kernel });
    exe.rdynamic = true;
    b.installArtifact(exe);

    // Lua's copy of the operation table, kept in the source tree for Lua to
    // require. kernel/protocol.zig writes it from the Machine, on the host;
    // CI fails if the committed copy is out of date.
    const protocol = b.addExecutable(.{ .name = "protocol", .root_module = b.createModule(.{
        .root_source_file = b.path("kernel/protocol.zig"),
        .target = b.graph.host,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = cModule(b, b.graph.host, .Debug, deps) }},
    }) });
    const update_protocol = b.addUpdateSourceFiles();
    update_protocol.addCopyFileToSource(b.addRunArtifact(protocol).captureStdOut(.{}), "lua-lib/protocol.lua");
    b.getInstallStep().dependOn(&update_protocol.step);

    // lua-lib/extensions/extensions.so, beside the Lua that loads it. It uses
    // the kernel's code but leaves Lua's symbols for stx to provide.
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
    // Extension tests run without stx, so they link their own Lua.
    const extension_tests_module = extensionsModule(b, target, optimize, c, secp256k1);
    extension_tests_module.linkLibrary(lua);
    const extension_tests = b.addTest(.{ .name = "extensions-test", .root_module = extension_tests_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(extension_tests).step);
}

/// The C code the kernel builds on.
const Deps = struct {
    lua_src: std.Build.LazyPath,
    secp256k1: *std.Build.Dependency,
    stb: *std.Build.Dependency,
    sdl: *std.Build.Dependency,
};

fn cModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, deps: Deps) *std.Build.Module {
    const translate_c = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("c.h", c_header),
        .target = target,
        .optimize = optimize,
    });
    translate_c.addIncludePath(deps.lua_src);
    translate_c.addIncludePath(deps.secp256k1.path("include"));
    translate_c.addIncludePath(deps.stb.path("stb"));
    return translate_c.createModule();
}

const UiBackend = enum { sdl, headless };

/// What the UI (kernel/ui) adds to the kernel: its backend, its font, the
/// rasterizer that bakes it and SDL's declarations (`sdl`). Only the SDL
/// backend links SDL itself.
fn addUi(b: *std.Build, kernel: *std.Build.Module, deps: Deps, backend: UiBackend) void {
    const sdl_header = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("sdl.h", "#include <SDL3/SDL.h>\n"),
        .target = kernel.resolved_target.?,
        .optimize = kernel.optimize.?,
    });
    sdl_header.addIncludePath(deps.sdl.path("include"));
    kernel.addImport("sdl", sdl_header.createModule());
    const options = b.addOptions();
    options.addOption(UiBackend, "ui", backend);
    kernel.addOptions("build_options", options);
    kernel.addAnonymousImport("font.ttf", .{ .root_source_file = b.dependency("dejavu", .{}).path("ttf/DejaVuSans.ttf") });
    kernel.addCSourceFile(.{ .file = b.addWriteFiles().add("stb_truetype.c", stb_truetype_c), .flags = &.{"-std=c99"} });
    kernel.addIncludePath(deps.stb.path("stb"));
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
    // The keychains of keychain.zig.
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

// SDL3, static, with only what windows need: video, rendering, keyboard and
// mouse. Audio, cameras, joysticks, haptics, sensors, the GPU API, power and
// dialogs are left out. On Linux SDL opens X11 and OpenGL with dlopen when a
// window first opens, so stx itself links no display library.
const sdl_config_common =
    \\#ifndef SDL_build_config_h_
    \\#define SDL_build_config_h_
    \\#include <SDL3/SDL_platform_defines.h>
    \\#define HAVE_GCC_ATOMICS 1
    \\#define HAVE_FLOAT_H 1
    \\#define HAVE_STDARG_H 1
    \\#define HAVE_STDDEF_H 1
    \\#define HAVE_STDINT_H 1
    \\#define HAVE_LIBC 1
    \\#define HAVE_INTTYPES_H 1
    \\#define HAVE_LIMITS_H 1
    \\#define HAVE_MATH_H 1
    \\#define HAVE_SIGNAL_H 1
    \\#define HAVE_STDIO_H 1
    \\#define HAVE_STDLIB_H 1
    \\#define HAVE_STRING_H 1
    \\#define HAVE_SYS_TYPES_H 1
    \\#define HAVE_WCHAR_H 1
    \\#define HAVE_MALLOC 1
    \\#define HAVE_GETENV 1
    \\#define HAVE_ABS 1
    \\#define HAVE_MEMSET 1
    \\#define HAVE_MEMCPY 1
    \\#define HAVE_MEMMOVE 1
    \\#define HAVE_MEMCMP 1
    \\#define HAVE_STRLEN 1
    \\#define HAVE_STRCHR 1
    \\#define HAVE_STRRCHR 1
    \\#define HAVE_STRSTR 1
    \\#define HAVE_STRTOL 1
    \\#define HAVE_STRTOUL 1
    \\#define HAVE_STRTOLL 1
    \\#define HAVE_STRTOULL 1
    \\#define HAVE_STRTOD 1
    \\#define HAVE_ATOI 1
    \\#define HAVE_ATOF 1
    \\#define HAVE_STRCMP 1
    \\#define HAVE_STRNCMP 1
    \\#define HAVE_VSSCANF 1
    \\#define HAVE_VSNPRINTF 1
    \\#define HAVE_ACOS 1
    \\#define HAVE_ACOSF 1
    \\#define HAVE_ASIN 1
    \\#define HAVE_ASINF 1
    \\#define HAVE_ATAN 1
    \\#define HAVE_ATANF 1
    \\#define HAVE_ATAN2 1
    \\#define HAVE_ATAN2F 1
    \\#define HAVE_CEIL 1
    \\#define HAVE_CEILF 1
    \\#define HAVE_COPYSIGN 1
    \\#define HAVE_COPYSIGNF 1
    \\#define HAVE_COS 1
    \\#define HAVE_COSF 1
    \\#define HAVE_EXP 1
    \\#define HAVE_EXPF 1
    \\#define HAVE_FABS 1
    \\#define HAVE_FABSF 1
    \\#define HAVE_FLOOR 1
    \\#define HAVE_FLOORF 1
    \\#define HAVE_FMOD 1
    \\#define HAVE_FMODF 1
    \\#define HAVE_LOG 1
    \\#define HAVE_LOGF 1
    \\#define HAVE_LOG10 1
    \\#define HAVE_LOG10F 1
    \\#define HAVE_LROUND 1
    \\#define HAVE_LROUNDF 1
    \\#define HAVE_MODF 1
    \\#define HAVE_MODFF 1
    \\#define HAVE_POW 1
    \\#define HAVE_POWF 1
    \\#define HAVE_ROUND 1
    \\#define HAVE_ROUNDF 1
    \\#define HAVE_SCALBN 1
    \\#define HAVE_SCALBNF 1
    \\#define HAVE_SIN 1
    \\#define HAVE_SINF 1
    \\#define HAVE_SQRT 1
    \\#define HAVE_SQRTF 1
    \\#define HAVE_TAN 1
    \\#define HAVE_TANF 1
    \\#define HAVE_TRUNC 1
    \\#define HAVE_TRUNCF 1
    \\#define SDL_AUDIO_DISABLED 1
    \\#define SDL_GPU_DISABLED 1
    \\#define SDL_CAMERA_DISABLED 1
    \\#define SDL_JOYSTICK_DISABLED 1
    \\#define SDL_HAPTIC_DISABLED 1
    \\#define SDL_HIDAPI_DISABLED 1
    \\#define SDL_POWER_DISABLED 1
    \\#define SDL_SENSOR_DISABLED 1
    \\#define SDL_DIALOG_DISABLED 1
    \\#define SDL_PROCESS_DUMMY 1
    \\#define SDL_DIALOG_DUMMY 1
    \\#define SDL_VIDEO_DRIVER_DUMMY 1
    \\#define SDL_VIDEO_DRIVER_OFFSCREEN 1
    \\
;

const sdl_config_linux =
    \\#define HAVE_ALLOCA_H 1
    \\#define HAVE_MALLOC_H 1
    \\#define HAVE_STRINGS_H 1
    \\#define HAVE_DLOPEN 1
    \\#define HAVE_SETENV 1
    \\#define HAVE_UNSETENV 1
    \\#define HAVE_PUTENV 1
    \\#define HAVE_STRTOK_R 1
    \\#define HAVE_STRNLEN 1
    \\#define HAVE_NANOSLEEP 1
    \\#define HAVE_CLOCK_GETTIME 1
    \\#define HAVE_GMTIME_R 1
    \\#define HAVE_LOCALTIME_R 1
    \\#define HAVE_NL_LANGINFO 1
    \\#define HAVE_SYSCONF 1
    \\#define HAVE_GETPAGESIZE 1
    \\#define HAVE_POLL 1
    \\#define HAVE_SIGACTION 1
    \\#define HAVE_SA_SIGACTION 1
    \\#define HAVE_SETJMP 1
    \\#define HAVE_O_CLOEXEC 1
    \\#define HAVE__EXIT 1
    \\#define HAVE_PTHREAD_SETNAME_NP 1
    \\#define HAVE_SEM_TIMEDWAIT 1
    \\#define SDL_LOADSO_DLOPEN 1
    \\#define SDL_THREAD_PTHREAD 1
    \\#define SDL_THREAD_PTHREAD_RECURSIVE_MUTEX 1
    \\#define SDL_TIME_UNIX 1
    \\#define SDL_TIMER_UNIX 1
    \\#define SDL_FILESYSTEM_UNIX 1
    \\#define SDL_FSOPS_POSIX 1
    \\#define SDL_VIDEO_DRIVER_X11 1
    \\#define SDL_VIDEO_DRIVER_X11_DYNAMIC "libX11.so.6"
    \\#define SDL_VIDEO_DRIVER_X11_DYNAMIC_XEXT "libXext.so.6"
    \\#define SDL_VIDEO_DRIVER_X11_SUPPORTS_GENERIC_EVENTS 1
    \\#define SDL_VIDEO_DRIVER_X11_HAS_XKBLOOKUPKEYSYM 1
    \\#define SDL_VIDEO_OPENGL 1
    \\#define SDL_VIDEO_OPENGL_GLX 1
    \\#define SDL_VIDEO_RENDER_OGL 1
    \\#endif
    \\
;

const sdl_config_macos =
    \\#define HAVE_ALLOCA_H 1
    \\#define HAVE_STRINGS_H 1
    \\#define HAVE_DLOPEN 1
    \\#define HAVE_SETENV 1
    \\#define HAVE_UNSETENV 1
    \\#define HAVE_PUTENV 1
    \\#define HAVE_STRTOK_R 1
    \\#define HAVE_STRNLEN 1
    \\#define HAVE_STRLCPY 1
    \\#define HAVE_STRLCAT 1
    \\#define HAVE_NANOSLEEP 1
    \\#define HAVE_CLOCK_GETTIME 1
    \\#define HAVE_GMTIME_R 1
    \\#define HAVE_LOCALTIME_R 1
    \\#define HAVE_NL_LANGINFO 1
    \\#define HAVE_SYSCONF 1
    \\#define HAVE_SYSCTLBYNAME 1
    \\#define HAVE_POLL 1
    \\#define HAVE_SIGACTION 1
    \\#define HAVE_SA_SIGACTION 1
    \\#define HAVE_SETJMP 1
    \\#define HAVE_O_CLOEXEC 1
    \\#define HAVE__EXIT 1
    \\#define SDL_LOADSO_DLOPEN 1
    \\#define SDL_THREAD_PTHREAD 1
    \\#define SDL_THREAD_PTHREAD_RECURSIVE_MUTEX 1
    \\#define SDL_TIME_UNIX 1
    \\#define SDL_TIMER_UNIX 1
    \\#define SDL_FILESYSTEM_COCOA 1
    \\#define SDL_FSOPS_POSIX 1
    \\#define SDL_VIDEO_DRIVER_COCOA 1
    \\#define SDL_VIDEO_METAL 1
    \\#define SDL_VIDEO_RENDER_METAL 1
    \\#define SDL_VIDEO_OPENGL 1
    \\#define SDL_VIDEO_OPENGL_CGL 1
    \\#define SDL_VIDEO_RENDER_OGL 1
    \\#endif
    \\
;

/// The source folders of SDL that every platform builds, then each
/// platform's own. Every .c file in them is built (and .m on macOS); what a
/// file does not need for this configuration compiles to nothing. A path to
/// a .c file builds just that file.
const sdl_dirs_common: []const []const u8 = &.{
    "src",              "src/atomic",         "src/audio",       "src/camera",
    "src/core",         "src/cpuinfo",        "src/dialog",      "src/dialog/dummy",
    "src/dynapi",       "src/events",         "src/filesystem",  "src/gpu",
    "src/haptic",       "src/hidapi",         "src/io",          "src/io/generic",
    "src/joystick",     "src/libm",           "src/locale",      "src/main",
    "src/main/generic", "src/misc",           "src/power",       "src/process",
    "src/process/dummy", "src/render",        "src/render/software", "src/render/opengl",
    "src/sensor",       "src/stdlib",         "src/storage",     "src/storage/generic",
    "src/thread",       "src/time",           "src/timer",       "src/tray",
    "src/tray/dummy",   "src/video",          "src/video/yuv2rgb", "src/video/dummy",
    "src/video/offscreen", "src/haptic/dummy",   "src/joystick/dummy", "src/sensor/dummy",
};
const sdl_dirs_linux: []const []const u8 = &.{
    "src/core/linux/SDL_threadprio.c", "src/core/unix", "src/video/x11",   "src/thread/pthread",
    "src/timer/unix",      "src/time/unix",   "src/loadso/dlopen", "src/filesystem/unix",
    "src/filesystem/posix", "src/locale/unix", "src/misc/unix",
};
const sdl_dirs_macos: []const []const u8 = &.{
    "src/core/unix",       "src/video/cocoa",   "src/render/metal",     "src/thread/pthread",
    "src/timer/unix",      "src/time/unix",     "src/loadso/dlopen",    "src/filesystem/cocoa",
    "src/filesystem/posix", "src/locale/macos", "src/misc/macos",      "src/tray/cocoa",
};

fn buildSdl(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const os = target.result.os.tag;
    const lib = b.addLibrary(.{
        .name = "SDL3",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const config: []const u8, const platform_dirs = switch (os) {
        .linux => .{ sdl_config_common ++ sdl_config_linux, sdl_dirs_linux },
        .macos => .{ sdl_config_common ++ sdl_config_macos, sdl_dirs_macos },
        else => @panic("windows are drawn with SDL only on Linux and macOS: build with -Dui=headless"),
    };
    const config_dir = b.addWriteFiles();
    _ = config_dir.add("SDL_build_config.h", config);
    const module = lib.root_module;
    module.addIncludePath(config_dir.getDirectory());
    module.addIncludePath(dep.path("include"));
    module.addIncludePath(dep.path("src"));
    const flags: []const []const u8 = &.{ "-std=gnu11", "-fno-strict-aliasing" };
    // SDL's Objective-C files need ARC, and use AppKit names that newer SDKs
    // mark deprecated.
    const objc_flags: []const []const u8 = &.{ "-fobjc-arc", "-Wno-deprecated-declarations" };
    const io = b.graph.io;
    for ([_][]const []const u8{ sdl_dirs_common, platform_dirs }) |dirs| {
        for (dirs) |path| {
            if (std.mem.endsWith(u8, path, ".c")) {
                module.addCSourceFile(.{ .file = dep.path(path), .flags = flags });
                continue;
            }
            var dir = dep.builder.root.openDir(io, path, .{ .iterate = true }) catch |err|
                std.debug.panic("cannot open SDL's {s}: {t}", .{ path, err });
            defer dir.close(io);
            var c_files: std.ArrayList([]const u8) = .empty;
            var objc_files: std.ArrayList([]const u8) = .empty;
            var entries = dir.iterate();
            while (entries.next(io) catch |err| std.debug.panic("cannot list SDL's {s}: {t}", .{ path, err })) |entry| {
                if (entry.kind != .file) continue;
                const files = if (std.mem.endsWith(u8, entry.name, ".c"))
                    &c_files
                else if (os == .macos and std.mem.endsWith(u8, entry.name, ".m"))
                    &objc_files
                else
                    continue;
                files.append(b.allocator, b.dupe(entry.name)) catch @panic("OOM");
            }
            for ([_]*std.ArrayList([]const u8){ &c_files, &objc_files }) |files| {
                std.mem.sortUnstable([]const u8, files.items, {}, struct {
                    fn lessThan(_: void, a: []const u8, z: []const u8) bool {
                        return std.mem.lessThan(u8, a, z);
                    }
                }.lessThan);
            }
            module.addCSourceFiles(.{ .root = dep.path(path), .files = c_files.items, .flags = flags });
            module.addCSourceFiles(.{ .root = dep.path(path), .files = objc_files.items, .flags = objc_flags });
        }
    }
    switch (os) {
        .macos => for ([_][]const u8{ "Cocoa", "Metal", "QuartzCore", "IOKit", "CoreVideo", "Carbon", "Foundation", "CoreFoundation", "UniformTypeIdentifiers" }) |name| {
            module.linkFramework(name, .{});
        },
        else => {},
    }
    lib.installHeadersDirectory(dep.path("include/SDL3"), "SDL3", .{});
    return lib;
}
