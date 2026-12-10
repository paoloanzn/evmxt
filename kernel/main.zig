//! Reads config.lua, then runs program.lua. Both are read from the working
//! directory. Exits 0 only when program.lua's main returns without an error.

const std = @import("std");
const runtime = @import("runtime.zig");
const Lua = lua.Lua;

// The kernel code lua-lib/extensions reuses, through the "kernel" module.
pub const crypto = @import("crypto/main.zig");
pub const evm = @import("evm/main.zig");
pub const hex = @import("hex.zig");
pub const lua = @import("lua/main.zig");

/// The chain program.lua runs against.
pub const Machine = evm.Machine;
const Runtime = runtime.Runtime(Machine);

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
    if (config.getField(-1, "rpc_url") != .string) {
        runtime.printError(io, "global_config.rpc_url must be a string", .{});
        return 1;
    }
    // The configuration state stays open while the runtime borrows the URL.
    const rpc_url = config.toString(-1).?;
    return if (Runtime.run(io, gpa, .{ .rpc_url = rpc_url, .environ = init.environ_map })) 0 else 1;
}

test {
    _ = crypto;
    _ = @import("datastruct/main.zig");
    _ = @import("ErrorMessage.zig");
    _ = evm;
    _ = hex;
    _ = lua;
    _ = @import("protocol.zig");
    _ = @import("rpc/main.zig");
    _ = runtime;
    _ = @import("Scratch.zig");
    _ = @import("Static.zig");
}
