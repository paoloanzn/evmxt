//! Runs program.lua: its `main` function is a coroutine that asks for work by
//! yielding one table at a time (see lua-lib/ops.lua):
//!
//! - an Op runs after every queued Op, and its response is passed back to Lua
//!   as the result of `coroutine.yield`;
//! - `{ async = op }` queues the Op without running it, and passes back a
//!   promise, `{ promise = n }`;
//! - a promise runs the queue up to its Op, and passes back that response.
//!
//! Queued Ops run one at a time, in send order. Those still queued when main
//! returns run before the program ends.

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

    // The queue table, kept in the registry (see Program).
    vm.createTable(0, 0);
    var program: Program = .{
        .ctx = .{
            .co = co,
            .io = io,
            .secp = secp,
            .state = &state,
            .rpc = &client,
            .scratch = scratch_owner.scratch(),
            .diag = &diag,
        },
        .scratch_owner = &scratch_owner,
        .queue = vm.ref(),
    };

    // Resume main until it returns or fails. Each yield must be one table.
    var nargs: c_int = 0;
    while (true) {
        var nresults: c_int = 0;
        switch (co.@"resume"(nargs, &nresults)) {
            // The Ops still queued run before the program ends.
            .ok => {
                program.runUntil(program.sent) catch return false;
                return true;
            },
            .yield => {
                if (nresults != 1) {
                    printError(io, "(c) error: Unexpected number of yielded values: {d}", .{nresults});
                    return false;
                }
                program.yielded() catch return false;
                nargs = 1;
            },
            else => {
                printError(io, "(lua) error: {s}", .{co.toString(-1) orelse "(null)"});
                return false;
            },
        }
    }
}

/// One run of main: what its Ops need, and the Ops it queued. A promise is
/// the position of its Op in the queue, counted from 1.
const Program = struct {
    ctx: ops.Ctx,
    scratch_owner: *mem.ScratchOwner,
    /// Registry reference to the queue table. It holds each queued Op until
    /// the Op runs, then its response until main resolves the promise.
    queue: c_int,
    /// Promises handed out so far.
    sent: lua.Integer = 0,
    /// Queued Ops that have run: promises 1 to `ran`.
    ran: lua.Integer = 0,

    const Stop = error{Stop};

    /// Print why the program stops, as one "(c) error:" line.
    fn fail(p: *Program, comptime format: []const u8, args: anytype) Stop {
        printError(p.ctx.io, "(c) error: " ++ format, args);
        return error.Stop;
    }

    /// Handle the table main yielded, on top of the stack, and replace it
    /// with what main receives.
    fn yielded(p: *Program) Stop!void {
        const co = p.ctx.co;
        if (!co.isTable(-1)) return p.fail("yielded value must be table", .{});
        if (co.rawGetField(-1, "async") != .nil) {
            // lua_stack = [yielded, operation]
            if (!co.isTable(-1)) return p.fail("async value must be table", .{});
            _ = try p.operation(-1);
            p.sent += 1;
            co.pushRef(p.queue);
            co.pushValue(-2);
            co.rawSetIndex(-2, p.sent);
            // lua_stack = [yielded, operation, queue]
            co.createTable(0, 1);
            co.pushInteger(p.sent);
            co.setField(-2, "promise");
            co.replace(-4);
            co.pop(2);
            return;
        }
        co.pop(1);
        if (co.rawGetField(-1, "promise") != .nil) return p.resolve();
        co.pop(1);
        // An Op sent without async runs after every Op queued before it.
        try p.runUntil(p.sent);
        try p.perform();
    }

    /// The operation of the Op table at `index`.
    fn operation(p: *Program, index: c_int) Stop!ops.Op {
        const co = p.ctx.co;
        _ = co.getField(index, "index");
        defer co.pop(1);
        const value = if (co.isInteger(-1)) co.toInteger(-1).? else return p.fail("Op.index must be an integer", .{});
        return std.enums.fromInt(ops.Op, value) orelse p.fail("Unknown operation index", .{});
    }

    /// Run the Op table on top of the stack and replace it with its response.
    fn perform(p: *Program) Stop!void {
        const co = p.ctx.co;
        const op = try p.operation(-1);
        _ = co.getField(-1, "index");
        _ = co.getField(-2, "data");
        // lua_stack = [operation, index, data]
        // Scratch memory lives for one operation; Lua copied the response.
        defer p.scratch_owner.reset();
        ops.run(op, p.ctx) catch |err| return switch (err) {
            error.OperationFailed => p.fail("{s}", .{p.ctx.diag.message}),
            error.ScratchFull => p.fail("{t} needs more than {d} MiB of scratch memory", .{ op, mem.scratch_size >> 20 }),
        };
        // Keep the response while removing the operation and its fields.
        co.replace(-4);
        co.pop(2);
    }

    /// Run queued Ops in send order until promise `n` has run, keeping each
    /// response in the queue table.
    fn runUntil(p: *Program, n: lua.Integer) Stop!void {
        const co = p.ctx.co;
        while (p.ran < n) {
            co.pushRef(p.queue);
            _ = co.rawGetIndex(-1, p.ran + 1);
            // lua_stack = [queue, operation]
            try p.perform();
            p.ran += 1;
            // nil marks a resolved promise, so a nil response is kept as the queue itself.
            if (co.isNil(-1)) {
                co.pop(1);
                co.pushValue(-1);
            }
            co.rawSetIndex(-2, p.ran);
            co.pop(1);
        }
    }

    /// Run the queue up to the promise on top of the stack, then replace the
    /// promise with its Op's response. A promise resolves once.
    fn resolve(p: *Program) Stop!void {
        const co = p.ctx.co;
        // lua_stack = [promise, n]
        const n = if (co.isInteger(-1)) co.toInteger(-1).? else return p.fail("promise value must be an integer", .{});
        co.pop(1);
        if (n < 1 or n > p.sent) return p.fail("Unknown promise", .{});
        try p.runUntil(n);
        co.pushRef(p.queue);
        if (co.rawGetIndex(-1, n) == .nil) return p.fail("Promise already resolved", .{});
        if (co.rawEqual(-1, -2)) {
            co.pop(1);
            co.pushNil();
        }
        // lua_stack = [promise, queue, response]
        co.pushNil();
        co.rawSetIndex(-3, n);
        co.replace(-3);
        co.pop(1);
    }
};
