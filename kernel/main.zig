//! Reads config.lua, then runs program.lua. Both are read from the working
//! directory. Exits 0 only when program.lua's main returns without an error.

const std = @import("std");
const runtime = @import("runtime.zig");
const ErrorMessage = @import("ErrorMessage.zig");
const Lua = lua.Lua;

// The kernel code lua-lib/extensions reuses, through the "kernel" module.
pub const crypto = @import("crypto/main.zig");
pub const evm = @import("evm/main.zig");
pub const hex = @import("hex.zig");
pub const hyperliquid = @import("hyperliquid/main.zig");
pub const lua = @import("lua/main.zig");
pub const solana = @import("solana/main.zig");

/// The chains program.lua runs against, each configured by its table in
/// global_config.
pub const Machine = runtime.Set(.{ evm.Machine, solana.Machine, hyperliquid.Machine });
const Runtime = runtime.Runtime(Machine);

/// The most text config.lua can hand the Machine, such as RPC URLs.
const config_text_size = 16 * 1024;

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const gpa = init.gpa;

    const config = Lua.init(&gpa) orelse {
        runtime.printError(io, "Failed to create Lua state", .{});
        return 1;
    };
    defer config.close();
    config.openLibs();

    if (!config.loadFile("config.lua") or !config.pcall(0, 0)) {
        runtime.printError(io, "Failed to load configuration: {s}", .{config.toString(-1) orelse "non-string Lua error"});
        return 1;
    }
    if (config.getGlobal("global_config") != .table) {
        runtime.printError(io, "global_config must be a table", .{});
        return 1;
    }
    // The Machine borrows the configuration's text until the program ends.
    var config_text: [config_text_size]u8 = undefined;
    var config_owner: std.heap.FixedBufferAllocator = .init(&config_text);
    var message: ErrorMessage = .{};
    const machine_config = lua.codec.readConfig(Machine.Config, "global_config", config, -1, .init(&config_owner), &message) catch |err| {
        switch (err) {
            error.OperationFailed => runtime.printError(io, "{s}", .{message.text}),
            error.ScratchFull => runtime.printError(io, "global_config holds more than {d} KiB of text", .{config_text_size >> 10}),
        }
        return 1;
    };
    return if (Runtime.run(io, gpa, init.environ_map, machine_config)) 0 else 1;
}

test {
    _ = crypto;
    _ = @import("datastruct/main.zig");
    _ = @import("ErrorMessage.zig");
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
}
