//! Reads config.lua, then runs program.lua. Both are read from the working
//! directory. Exits 0 only when program.lua's main returns without an error.

const std = @import("std");
const runtime = @import("runtime.zig");
const Lua = lua.Lua;

// The kernel code lua-lib/extensions reuses, through the "kernel" module.
pub const crypto = @import("crypto/main.zig");
pub const eth = @import("eth.zig");
pub const hex = @import("hex.zig");
pub const lua = @import("lua/main.zig");
pub const mem = @import("mem.zig");

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const heap: mem.Heap = .{ .gpa = init.gpa };

    const config = Lua.init(&heap) orelse {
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
    return if (runtime.run(io, &heap, init.environ_map, rpc_url)) 0 else 1;
}

test {
    _ = @import("abi.zig");
    _ = crypto;
    _ = @import("datastruct/main.zig");
    _ = hex;
    _ = @import("lua_abi.zig");
    _ = mem;
    _ = @import("ops.zig");
    _ = @import("protocol.zig");
    _ = @import("rlp.zig");
    _ = @import("rpc/main.zig");
    _ = @import("tx.zig");
    _ = runtime;
}
