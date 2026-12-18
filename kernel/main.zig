//! Reads config.lua, then runs program.lua and the windows it opens. Both
//! are read from the working directory. Exits 0 only when program.lua's
//! main returns, and every window closes, without an error.

const std = @import("std");
const runtime = @import("runtime.zig");
const Lua = lua.Lua;

// The kernel code lua-lib/extensions reuses, through the "kernel" module.
pub const Diagnostic = @import("Diagnostic.zig");
pub const crypto = @import("crypto/main.zig");
pub const evm = @import("evm/main.zig");
pub const hex = @import("hex.zig");
pub const hyperliquid = @import("hyperliquid/main.zig");
pub const lua = @import("lua/main.zig");
pub const solana = @import("solana/main.zig");
pub const ui = @import("ui/main.zig");
const build_options = @import("build_options");

/// The chains program.lua runs against, each configured by its table in
/// global_config.
pub const Machine = runtime.Set(.{ evm.Machine, solana.Machine, hyperliquid.Machine });
/// Where windows are drawn: on the desktop, or nowhere, for tests
/// (`zig build -Dui=headless`).
const Backend = switch (build_options.ui) {
    .sdl => ui.Sdl,
    .headless => ui.Headless,
};
const Runtime = runtime.Runtime(Machine, Backend);

/// The most text config.lua can hand the Machine, such as RPC URLs.
const config_text_size = 16 * 1024;

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const gpa = init.gpa;

    const config = Lua.init(&gpa) orelse {
        Diagnostic.print(io, "failed to create a Lua state", .{});
        return 1;
    };
    defer config.close();
    config.openLibs();

    if (!config.loadFile("config.lua") or !config.pcall(0, 0)) {
        Diagnostic.print(io, "failed to load config.lua: {s}", .{config.toString(-1) orelse "a Lua error that is not a string"});
        return 1;
    }
    if (config.getGlobal("global_config") != .table) {
        Diagnostic.print(io, "global_config must be a table", .{});
        return 1;
    }
    // The Machine and the UI borrow the configuration's text until the program ends.
    var config_text: [config_text_size]u8 = undefined;
    var config_owner: std.heap.FixedBufferAllocator = .init(&config_text);
    var message: Diagnostic = .{};
    const machine_config = lua.codec.readConfig(Machine.Config, "global_config", config, -1, .init(&config_owner), &message) catch |err|
        return configFailed(io, err, &message);
    // global_config.ui configures where windows are drawn.
    const ui_config: Runtime.UiConfig = switch (config.rawGetField(-1, "ui")) {
        .nil => .{},
        .table => lua.codec.readConfig(Runtime.UiConfig, "global_config.ui", config, -1, .init(&config_owner), &message) catch |err|
            return configFailed(io, err, &message),
        else => {
            Diagnostic.print(io, "global_config.ui must be a table", .{});
            return 1;
        },
    };
    return if (Runtime.run(io, gpa, init.environ_map, machine_config, ui_config)) 0 else 1;
}

fn configFailed(io: std.Io, err: lua.codec.Error, message: *Diagnostic) u8 {
    switch (err) {
        error.Failed => message.report(io),
        error.ScratchFull => Diagnostic.print(io, "global_config holds more than {d} KiB of text", .{config_text_size >> 10}),
    }
    return 1;
}

test {
    _ = crypto;
    _ = @import("datastruct/main.zig");
    _ = @import("Diagnostic.zig");
    _ = evm;
    _ = hex;
    _ = hyperliquid;
    _ = lua;
    _ = @import("protocol.zig");
    _ = @import("rpc/main.zig");
    _ = runtime;
    _ = @import("Scratch.zig");
    _ = solana;
    _ = @import("Static.zig");
    _ = ui;
}
