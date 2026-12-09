//! Runs program.lua: its `main` function is a coroutine that yields one Op
//! table at a time (see lua-lib/ops.lua). Each Op is handled here and its
//! response is passed back to Lua as the result of `coroutine.yield`.

const std = @import("std");
const crypto = @import("crypto.zig");
const lua = @import("lua.zig");
const mem = @import("mem.zig");
const ops = @import("ops.zig");
const rpc = @import("rpc.zig");

const Lua = lua.Lua;

const program_path = "program.lua";

/// Print one error line to stderr.
pub fn printError(io: std.Io, comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    writer.interface.print(format ++ "\n", args) catch return;
    writer.interface.flush() catch return;
}

/// Run program.lua; false if loading it, an operation or main fails.
pub fn run(io: std.Io, heap: *const mem.Heap, environ: *const std.process.Environ.Map, rpc_url: [:0]const u8) bool {
    const vm = Lua.init(heap) orelse {
        printError(io, "(c) error: Failed to create Lua state", .{});
        return false;
    };
    defer vm.close();
    vm.openLibs();

    const co = vm.newThread();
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

    var state: ops.State = .{};
    defer state.deinit();
    var client: rpc.Client = undefined;
    client.init(heap, io, rpc_url, environ);
    defer client.deinit();
    var diag: ops.Diag = .{};

    // Everything sized once comes from static memory, before the first Op.
    var static_owner: mem.StaticOwner = .init(mem.programRegion());
    const static = static_owner.static();
    var scratch_owner = mem.ScratchOwner.init(static, mem.scratch_size) catch {
        printError(io, "(c) error: static memory is too small", .{});
        return false;
    };
    var seed: [32]u8 = undefined;
    io.random(&seed);
    const secp = crypto.Secp256k1.init(static, &seed) catch {
        printError(io, "(c) error: static memory is too small", .{});
        return false;
    };
    defer secp.deinit();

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
                const op = std.enums.fromInt(ops.Op, index) orelse {
                    printError(io, "(c) error: Unknown operation index", .{});
                    return false;
                };
                // Scratch memory lives for one operation; Lua copied the response.
                defer scratch_owner.reset();
                ops.run(op, .{
                    .co = co,
                    .io = io,
                    .secp = secp,
                    .state = &state,
                    .rpc = &client,
                    .scratch = scratch_owner.scratch(),
                    .diag = &diag,
                }) catch |err| {
                    switch (err) {
                        error.OperationFailed => printError(io, "(c) error: {s}", .{diag.message}),
                        error.ScratchFull => printError(io, "(c) error: {t} needs more than {d} MiB of scratch memory", .{ op, mem.scratch_size >> 20 }),
                    }
                    return false;
                };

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
