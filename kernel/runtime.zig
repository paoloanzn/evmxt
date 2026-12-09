//! Runs program.lua: its `main` function is a coroutine that asks for work by
//! yielding one table at a time (see lua-lib/ops.lua):
//!
//! - an Op is sent, and its response is passed back to Lua as the result of
//!   `coroutine.yield`;
//! - `{ async = op }` sends the Op and passes back a promise,
//!   `{ promise = n }`, without waiting for it;
//! - a promise waits for its Op and passes back that response.
//!
//! Two threads share the work. The main thread runs Lua: it copies each sent
//! Op out of Lua (ops.copy) and puts it on the `todo` queue. The op thread
//! runs the Ops one at a time, in send order, and puts each outcome on the
//! `done` queue. The main thread then moves the response into Lua (ops.push).
//! Only the op thread touches the kernel state, the RPC client and
//! secp256k1, and only the main thread touches Lua. The queues and the two
//! scratch rings (mem.Ring) are all they share.
//!
//! Bad Op data stops the program when the Op is sent. A failed Op stops the
//! op thread, so no later Op runs, and the main thread stops the program at
//! its next send or wait. Ops still queued when main returns run before the
//! program ends.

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

    var executor: Executor = .{
        .io = io,
        .secp = undefined,
        .state = .{},
        .rpc = undefined,
        .todo = undefined,
        .done = undefined,
        .requests = undefined,
        .results = undefined,
    };
    defer executor.state.deinit();
    executor.rpc.init(heap, io, rpc_url, environ);
    defer executor.rpc.deinit();

    // Everything sized once comes from static memory, before the first Op.
    var static_owner: mem.StaticOwner = .init(mem.programRegion());
    const static = static_owner.static();
    var seed: [32]u8 = undefined;
    io.random(&seed);
    executor.secp = crypto.Secp256k1.init(static, &seed) catch return staticFull(io);
    defer executor.secp.deinit();
    executor.requests = mem.Ring.init(static, mem.request_ring_size) catch return staticFull(io);
    executor.results = mem.Ring.init(static, mem.result_ring_size) catch return staticFull(io);
    const todo = static.alloc(Todo, max_pending) catch return staticFull(io);
    const done = static.alloc(Done, max_pending) catch return staticFull(io);
    executor.todo = .init(todo);
    executor.done = .init(done);
    // Requests and results can hold private keys.
    defer std.crypto.secureZero(u8, std.mem.sliceAsBytes(todo));
    defer std.crypto.secureZero(u8, std.mem.sliceAsBytes(done));

    var op_thread = io.concurrent(Executor.loop, .{&executor}) catch {
        printError(io, "(c) error: Failed to start the op thread", .{});
        return false;
    };
    defer executor.shutdown(&op_thread);

    // The table of responses waiting for main, kept in the registry (see Program).
    vm.createTable(0, 0);
    var program: Program = .{ .co = co, .executor = &executor, .responses = vm.ref() };

    // Resume main until it returns or fails. Each yield must be one table.
    var nargs: c_int = 0;
    while (true) {
        var nresults: c_int = 0;
        switch (co.@"resume"(nargs, &nresults)) {
            // The Ops still queued run before the program ends.
            .ok => {
                while (program.received < program.sent) _ = program.collect(true) catch return false;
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

fn staticFull(io: std.Io) bool {
    printError(io, "(c) error: static memory is too small", .{});
    return false;
}

/// How many Ops can be sent and not yet back in Lua at once.
const max_pending = 64;

/// A copied Op, from the main thread to the op thread.
const Todo = struct {
    request: ops.Request,
    /// Where the request's frame ends, for `requests.release`.
    end: u64,
};

/// What an Op returned, from the op thread back to the main thread.
const Done = struct {
    outcome: ops.Error!ops.Result,
    /// Where the outcome's frame ends, for `results.release`.
    end: u64,
};

/// The op thread: the only code that runs Ops and touches the kernel state,
/// the RPC client and secp256k1.
const Executor = struct {
    io: std.Io,
    secp: crypto.Secp256k1,
    state: ops.State,
    rpc: rpc.Client,
    diag: ops.Diag = .{},
    todo: std.Io.Queue(Todo),
    done: std.Io.Queue(Done),
    /// The main thread fills it with copied Ops; the op thread frees them.
    requests: mem.Ring,
    /// The op thread runs Ops in it; the main thread frees their results.
    results: mem.Ring,
    stopping: std.atomic.Value(bool) = .init(false),

    /// Run Ops in send order until the queue closes or an Op fails.
    fn loop(e: *Executor) void {
        while (e.todo.getOne(e.io)) |next| {
            var todo = next;
            defer todo.request.wipe();
            if (e.stopping.load(.acquire)) return;
            var frame = e.resultFrame() orelse return;
            const outcome = ops.run(&todo.request, .{
                .io = e.io,
                .secp = e.secp,
                .state = &e.state,
                .rpc = &e.rpc,
                .scratch = frame.scratch(),
                .diag = &e.diag,
            }) catch |err| switch (err) {
                error.ScratchFull => e.diag.fail("{t} needs more than {d} KiB of scratch memory", .{ todo.request, e.results.frame_size >> 10 }),
                else => |other| other,
            };
            e.requests.release(e.io, todo.end);
            e.done.putOne(e.io, .{ .outcome = outcome, .end = e.results.commit(&frame) }) catch return;
            // Nothing after a failed Op runs.
            _ = outcome catch return;
        } else |_| {}
    }

    /// The next frame of the result ring, once the main thread has released
    /// room for it; null when the program is stopping.
    fn resultFrame(e: *Executor) ?mem.Ring.Frame {
        while (true) {
            const seen = e.results.releases.load(.acquire);
            if (e.results.begin()) |frame| return frame;
            if (e.stopping.load(.acquire)) return null;
            e.results.waitRelease(e.io, seen) catch return null;
        }
    }

    /// Let the op thread finish the Op it is running, skip the rest, and
    /// wait for it to exit.
    fn shutdown(e: *Executor, op_thread: *std.Io.Future(void)) void {
        e.stopping.store(true, .release);
        e.todo.close(e.io);
        e.results.wake(e.io);
        op_thread.await(e.io);
    }
};

/// The main thread's side of one run of main: sending Ops, and moving their
/// responses into Lua. A promise is the position of its Op in send order,
/// counted from 1.
const Program = struct {
    co: Lua,
    executor: *Executor,
    /// Registry reference to the table of responses main has not taken yet,
    /// keyed by promise.
    responses: c_int,
    /// Ops sent so far.
    sent: lua.Integer = 0,
    /// Responses moved into Lua: promises 1 to `received`.
    received: lua.Integer = 0,
    /// Why ops.copy refused an Op.
    diag: ops.Diag = .{},

    const Stop = error{Stop};

    /// Print why the program stops, as one "(c) error:" line.
    fn fail(p: *Program, comptime format: []const u8, args: anytype) Stop {
        printError(p.executor.io, "(c) error: " ++ format, args);
        return error.Stop;
    }

    /// Handle the table main yielded, on top of the stack, and replace it
    /// with what main receives.
    fn yielded(p: *Program) Stop!void {
        const co = p.co;
        if (!co.isTable(-1)) return p.fail("yielded value must be table", .{});
        if (co.rawGetField(-1, "async") != .nil) {
            // lua_stack = [yielded, operation]
            if (!co.isTable(-1)) return p.fail("async value must be table", .{});
            try p.send();
            co.pop(1);
            co.createTable(0, 1);
            co.pushInteger(p.sent);
            co.setField(-2, "promise");
            co.replace(-2);
            return;
        }
        co.pop(1);
        if (co.rawGetField(-1, "promise") != .nil) {
            // lua_stack = [promise, n]
            const n = if (co.isInteger(-1)) co.toInteger(-1).? else return p.fail("promise value must be an integer", .{});
            co.pop(1);
            if (n < 1 or n > p.sent) return p.fail("Unknown promise", .{});
            return p.take(n);
        }
        co.pop(1);
        // An Op sent without async: wait for it at once.
        try p.send();
        return p.take(p.sent);
    }

    /// The operation of the Op table at `index`.
    fn operation(p: *Program, index: c_int) Stop!ops.Op {
        const co = p.co;
        _ = co.getField(index, "index");
        defer co.pop(1);
        const value = if (co.isInteger(-1)) co.toInteger(-1).? else return p.fail("Op.index must be an integer", .{});
        return std.enums.fromInt(ops.Op, value) orelse p.fail("Unknown operation index", .{});
    }

    /// Copy the Op table on top of the stack and queue it,
    /// leaving the stack as it was.
    fn send(p: *Program) Stop!void {
        const co = p.co;
        const e = p.executor;
        const op = try p.operation(-1);
        // Collect what is done, so that a failed Op stops the program here.
        while (try p.collect(false)) {}
        // Wait for room for the copy.
        var frame = while (true) {
            if (p.sent - p.received < max_pending) if (e.requests.begin()) |frame| break frame;
            _ = try p.collect(true);
        };

        _ = co.getField(-1, "index");
        _ = co.getField(-2, "data");
        // lua_stack = [operation, index, data]
        var request = ops.copy(op, co, frame.scratch(), &p.diag) catch |err| return switch (err) {
            error.OperationFailed => p.fail("{s}", .{p.diag.message}),
            error.ScratchFull => p.fail("{t} needs more than {d} KiB of scratch memory", .{ op, e.requests.frame_size >> 10 }),
        };
        co.pop(2);
        defer request.wipe();
        e.todo.putOne(e.io, .{ .request = request, .end = e.requests.commit(&frame) }) catch
            return p.fail("The op thread stopped", .{});
        p.sent += 1;
    }

    /// Push the response to promise `n`, after waiting for it, in place of
    /// the value on top of the stack. A promise resolves once.
    fn take(p: *Program, n: lua.Integer) Stop!void {
        const co = p.co;
        while (p.received < n) _ = try p.collect(true);
        co.pushRef(p.responses);
        if (co.rawGetIndex(-1, n) == .nil) return p.fail("Promise already resolved", .{});
        // lua_stack = [yielded, responses, response]
        co.pushNil();
        co.rawSetIndex(-3, n);
        co.replace(-3);
        co.pop(1);
    }

    /// Move the next finished Op's response into the responses table and
    /// free its frame, waiting for it if `wait`. Returns false when none was
    /// ready. A failed Op stops the program.
    fn collect(p: *Program, wait: bool) Stop!bool {
        const co = p.co;
        const e = p.executor;
        var done: [1]Done = undefined;
        const got = e.done.get(e.io, &done, @intFromBool(wait)) catch return p.fail("The op thread stopped", .{});
        if (got == 0) return false;
        var result = done[0].outcome catch return p.fail("{s}", .{e.diag.message});
        p.received += 1;
        co.pushRef(p.responses);
        ops.push(co, &result);
        co.rawSetIndex(-2, p.received);
        co.pop(1);
        e.results.release(e.io, done[0].end);
        return true;
    }
};
