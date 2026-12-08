//! Runs program.lua: its `main` function is a coroutine that yields one Op
//! table at a time (see lua-lib/ops.lua). Each Op is handled here and its
//! response is passed back to Lua as the result of `coroutine.yield`.

const std = @import("std");
const c = @import("c");
const lua = @import("lua.zig");
const mem = @import("mem.zig");

const Lua = lua.Lua;

const program_path = "program.lua";

/// Values are the dispatch indices used by lua-lib/ops.lua.
pub const Op = enum(u8) {
    call = 0,
    wallet_create = 1,
    get_chain_id = 2,
    set_wallet = 3,
    get_nonce = 4,
    set_gas = 5,
    get_balance = 6,
    eth_call = 7,
};

/// Print one error line to stderr.
pub fn printError(io: std.Io, comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    writer.interface.print(format ++ "\n", args) catch return;
    writer.interface.flush() catch return;
}

/// Run program.lua; false if loading it, an operation or main fails.
pub fn run(io: std.Io, heap: *const mem.Heap, rpc_url: [:0]const u8) bool {
    const state = Lua.init(heap) orelse {
        printError(io, "(c) error: Failed to create Lua state", .{});
        return false;
    };
    defer state.close();
    state.openLibs();

    const co = state.newThread();
    if (!co.loadFile(program_path)) {
        printError(io, "(lua) error: Error loading {s}: {s}", .{ program_path, co.toString(-1) orelse "(null)" });
        return false;
    }
    if (!co.pcall(0, 1)) {
        printError(io, "(lua) error: Error running {s}: {s}", .{ program_path, co.toString(-1) orelse "(null)" });
        return false;
    }
    // lua_stack = [{main}]
    if (!co.isTable(-1)) {
        printError(io, "(c) error: {s} must return a table", .{program_path});
        return false;
    }
    _ = co.getField(-1, "main");
    co.remove(-2);
    // lua_stack = [main]
    if (!co.isFunction(-1)) {
        printError(io, "(c) error: {s} must return a table containing " ++
            "'main = function() ... end'", .{program_path});
        return false;
    }

    var ctx = std.mem.zeroes(c.lua_runtime_ctx);
    ctx.rpc_url = rpc_url.ptr;

    // Resume main until it returns or fails. Each yield must be one Op table.
    var nargs: c_int = 0;
    while (true) {
        var nresults: c_int = 0;
        switch (co.@"resume"(nargs, &nresults)) {
            .ok => return true,
            .yield => {
                if (nresults != 1) {
                    printError(io, "(c) error: Unexpected number of yielded values: {d}", .{nresults});
                    return false;
                }
                if (!co.isTable(-1)) {
                    printError(io, "(c) error: yielded value must be table", .{});
                    return false;
                }
                _ = co.getField(-1, "index");
                _ = co.getField(-2, "data");
                // lua_stack = [yielded operation, index, data]
                const index = if (co.isInteger(-2)) co.toInteger(-2).? else {
                    printError(io, "(c) error: Op.index must be an integer", .{});
                    return false;
                };
                const op = std.enums.fromInt(Op, index) orelse {
                    printError(io, "(c) error: Unknown operation index", .{});
                    return false;
                };
                if (!dispatch(op, co, &ctx)) return false;

                // Keep the response while removing the yielded operation and its fields.
                co.replace(-4);
                co.pop(2);
                nargs = 1;
            },
            else => {
                printError(io, "(lua) error: {s}", .{co.toString(-1) orelse "(null)"});
                return false;
            },
        }
    }
}

fn dispatch(op: Op, co: Lua, ctx: *c.lua_runtime_ctx) bool {
    const L = co.L;
    return 0 != switch (op) {
        .call => c.operation_call(L, ctx),
        .wallet_create => c.operation_create_wallet(L, ctx),
        .get_chain_id => c.operation_get_chain_id(L, ctx),
        .set_wallet => c.operation_set_wallet(L, ctx),
        .get_nonce => c.operation_get_nonce(L, ctx),
        .set_gas => c.operation_set_gas(L, ctx),
        .get_balance => c.operation_get_balance(L, ctx),
        .eth_call => c.operation_eth_call(L, ctx),
    };
}
