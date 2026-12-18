//! Runs program.lua against a Machine, usually a `Set` of one Machine per
//! chain: its `main` function is a coroutine
//! that asks for work by yielding one table at a time (see lua-lib/ops.lua):
//!
//! - an Op is sent, and its response is passed back to Lua as the result of
//!   `coroutine.yield`;
//! - `{ async = op }` sends the Op and passes back a promise,
//!   `{ promise = n }`, without waiting for it;
//! - a promise waits for its Op and passes back that response.
//!
//! Two threads share the work. The main thread runs Lua: it reads each sent
//! Op's input out of Lua (kernel/lua/codec.zig) and sends it on the
//! `requests` channel. The op thread runs the Ops on the Machine one at a
//! time, in send order, and sends each outcome on the `results` channel. The
//! main thread then pushes the result into Lua. Only the op thread touches
//! the Machine, and only the main thread touches Lua. The two channels are
//! all they share.
//!
//! Bad Op data stops the program when the Op is sent. A failed Op stops the
//! op thread, so no later Op runs, and the main thread stops the program at
//! its next send or wait. Ops still queued when main returns run before the
//! program ends.

const std = @import("std");
const codec = @import("lua/codec.zig");
const datastruct = @import("datastruct/main.zig");
const lua = @import("lua/main.zig");

const Error = @import("Error.zig");
const Lua = lua.Lua;
const Scratch = @import("Scratch.zig");
const Static = @import("Static.zig");

const program_path = "program.lua";

/// The main thread copies each operation out of Lua into this ring, and the
/// op thread frees the copy once the operation has run.
const request_ring_size = 1024 * 1024;

/// The op thread runs each operation in a frame of this ring (its working
/// memory and reply), and the main thread frees it once the result is in Lua.
const result_ring_size = 3 * 1024 * 1024;

/// Print one error line to stderr.
pub fn printError(io: std.Io, comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    writer.interface.print(format ++ "\n", args) catch return;
    writer.interface.flush() catch return;
}

/// How many Ops can be sent and not yet back in Lua at once.
const max_pending = 64;

/// What operations fail with: a message, or scratch memory running out.
pub const Failure = Error.Failure || Scratch.Error;

/// The runtime for one Machine: a type that owns the operations' state and
/// services, and declares
///
/// - `Operation`, an enum(u8) of its operations, valued by dispatch index
///   (in a Set's member, by order from 0);
/// - `fn Request(comptime Operation) type` and `fn Result(comptime
///   Operation) type`, each operation's input and result, which
///   kernel/lua/codec.zig reads from and pushes to Lua;
/// - `fn execute(*Machine, comptime op: Operation, *const Request(op),
///   Scratch, *Error) Failure!Result(op)`, which runs one;
/// - `Config`, its settings from config.lua, a struct whose fields all have
///   defaults (see `codec.readConfig`);
/// - `fn init(*Machine, std.mem.Allocator, Static, std.Io, *const
///   std.process.Environ.Map, Config) Static.Error!void` and `fn
///   deinit(*Machine) void`.
///
/// Optionally, `static_size: usize`, the most Static memory `init` takes
/// (default 0). A Set's member also declares `name`, a string.
pub fn Runtime(comptime Machine: type) type {
    comptime checkMachine(Machine);
    return struct {
        pub const Operation = Machine.Operation;

        /// An Op read out of Lua, its input already checked: one field per
        /// operation. Slices point into the request frame.
        pub const Request = Union(Machine.Request);

        /// What an Op returned. Slices point into its scratch, the result frame.
        pub const Result = Union(Machine.Result);

        /// Read Ops, from the main thread to the op thread.
        const Requests = datastruct.Channel(Request);

        /// What each Op returned, from the op thread back to the main thread.
        const Results = datastruct.Channel(Failure!Result);

        /// The static region, reserved in the program image (.bss). Pages
        /// that are never touched cost nothing.
        const static_size = request_ring_size + result_ring_size +
            if (@hasDecl(Machine, "static_size")) Machine.static_size else 0;
        var static_region: [static_size]u8 align(std.heap.page_size_min) = undefined;

        fn Union(comptime Payload: anytype) type {
            const tags = std.meta.tags(Operation);
            var names: [tags.len][]const u8 = undefined;
            var types: [tags.len]type = undefined;
            for (tags, &names, &types) |op, *name, *T| {
                name.* = @tagName(op);
                T.* = Payload(op);
            }
            return @Union(.auto, Operation, &names, &types, &@splat(.{}));
        }

        /// Read the input of `op` from the Op table at `index`, leaving the
        /// stack as it was.
        fn read(op: Operation, co: Lua, index: c_int, s: Scratch, message: *Error) Failure!Request {
            return switch (op) {
                inline else => |tag| @unionInit(Request, @tagName(tag), try codec.read(Machine.Request(tag), @tagName(tag), co, index, s, message)),
            };
        }

        fn execute(machine: *Machine, request: *const Request, s: Scratch, message: *Error) Failure!Result {
            return switch (request.*) {
                inline else => |*input, tag| @unionInit(Result, @tagName(tag), try machine.execute(tag, input, s, message)),
            };
        }

        /// Push a Result as the Op's response, then wipe it: results and
        /// requests can hold private keys.
        fn push(co: Lua, result: *Result) void {
            switch (result.*) {
                inline else => |*value, tag| codec.push(co, Machine.Result(tag), value),
            }
            wipe(result);
        }

        fn wipe(value: anytype) void {
            std.crypto.secureZero(u8, std.mem.asBytes(value));
        }

        /// Run program.lua; false if loading it, an operation or main fails.
        pub fn run(io: std.Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, config: Machine.Config) bool {
            const vm = Lua.init(&gpa) orelse {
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

            // Everything sized once comes from static memory, before the first Op.
            var static_owner: std.heap.FixedBufferAllocator = .init(&static_region);
            const static: Static = .init(&static_owner);
            var machine: Machine = undefined;
            machine.init(gpa, static, io, environ, config) catch return staticFull(io);
            defer machine.deinit();

            var executor: Executor = .{ .io = io, .machine = &machine, .requests = undefined, .results = undefined };
            const requests = static.alloc(Requests.Item, max_pending) catch return staticFull(io);
            const results = static.alloc(Results.Item, max_pending) catch return staticFull(io);
            executor.requests = .init(static.alignedAlloc(u8, datastruct.Ring.alignment, request_ring_size) catch return staticFull(io), requests);
            executor.results = .init(static.alignedAlloc(u8, datastruct.Ring.alignment, result_ring_size) catch return staticFull(io), results);
            // Requests and results can hold private keys.
            defer std.crypto.secureZero(u8, std.mem.sliceAsBytes(requests));
            defer std.crypto.secureZero(u8, std.mem.sliceAsBytes(results));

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

        /// The op thread: the only code that touches the Machine.
        const Executor = struct {
            io: std.Io,
            machine: *Machine,
            message: Error = .{},
            /// The op thread frees each read Op once it has run.
            requests: Requests,
            /// The op thread runs each Op in a frame of this channel; the
            /// main thread frees it once the result is in Lua.
            results: Results,

            /// Run Ops in send order until the program stops or an Op fails.
            fn loop(e: *Executor) void {
                while (e.requests.receive(e.io)) |next| {
                    var request = next;
                    defer wipe(&request.value);
                    // Ops still queued when the program stops do not run.
                    if (e.requests.isClosed()) return;
                    var frame = e.results.begin(e.io) catch return;
                    const outcome = execute(e.machine, &request.value, .init(&frame.bump), &e.message) catch |err| switch (err) {
                        error.ScratchFull => e.message.fail("{t} needs more than {d} KiB of scratch memory", .{ request.value, e.results.ring.frame_size >> 10 }),
                        else => |other| other,
                    };
                    e.requests.release(e.io, &request);
                    e.results.send(e.io, &frame, outcome) catch return;
                    // Nothing after a failed Op runs.
                    _ = outcome catch return;
                } else |_| {}
            }

            /// Let the op thread finish the Op it is running, skip the rest,
            /// and wait for it to exit.
            fn shutdown(e: *Executor, op_thread: *std.Io.Future(void)) void {
                e.requests.close(e.io);
                e.results.close(e.io);
                op_thread.await(e.io);
            }
        };

        /// The main thread's side of one run of main: sending Ops, and
        /// moving their responses into Lua. A promise is the position of its
        /// Op in send order, counted from 1.
        const Program = struct {
            co: Lua,
            executor: *Executor,
            /// Registry reference to the table of responses main has not
            /// taken yet, keyed by promise.
            responses: c_int,
            /// Ops sent so far.
            sent: lua.Integer = 0,
            /// Responses moved into Lua: promises 1 to `received`.
            received: lua.Integer = 0,
            /// Why an Op's input was refused.
            message: Error = .{},

            const Stop = error{Stop};

            /// Print why the program stops, as one "(c) error:" line.
            fn fail(p: *Program, comptime format: []const u8, args: anytype) Stop {
                printError(p.executor.io, "(c) error: " ++ format, args);
                return error.Stop;
            }

            /// Handle the table main yielded, on top of the stack, and
            /// replace it with what main receives.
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
            fn operation(p: *Program, index: c_int) Stop!Operation {
                const co = p.co;
                _ = co.getField(index, "index");
                defer co.pop(1);
                const value = if (co.isInteger(-1)) co.toInteger(-1).? else return p.fail("Op.index must be an integer", .{});
                return std.enums.fromInt(Operation, value) orelse p.fail("Unknown operation index", .{});
            }

            /// Read the Op table on top of the stack and queue it, leaving
            /// the stack as it was.
            fn send(p: *Program) Stop!void {
                const co = p.co;
                const e = p.executor;
                const op = try p.operation(-1);
                // Collect what is done, so that a failed Op stops the program here.
                while (try p.collect(false)) {}
                // Wait for room for the request.
                var frame = while (true) {
                    if (p.sent - p.received < max_pending) if (e.requests.tryBegin()) |frame| break frame;
                    _ = try p.collect(true);
                };

                var request = read(op, co, -1, .init(&frame.bump), &p.message) catch |err| return switch (err) {
                    error.OperationFailed => p.fail("{s}", .{p.message.text}),
                    error.ScratchFull => p.fail("{t} needs more than {d} KiB of scratch memory", .{ op, e.requests.ring.frame_size >> 10 }),
                };
                defer wipe(&request);
                // Only shutdown closes the channel, and room was made above.
                e.requests.send(e.io, &frame, request) catch |err| Error.panic("sending a request failed while the program runs: {t}", .{err});
                p.sent += 1;
            }

            /// Push the response to promise `n`, after waiting for it, in
            /// place of the value on top of the stack. A promise resolves once.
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

            /// Move the next finished Op's response into the responses table
            /// and free its frame, waiting for it if `wait`. Returns false
            /// when none was ready. A failed Op stops the program.
            fn collect(p: *Program, wait: bool) Stop!bool {
                const co = p.co;
                const e = p.executor;
                // Only shutdown closes the channel.
                const next: ?Results.Item = if (wait)
                    e.results.receive(e.io) catch |err| Error.panic("receiving a result failed while the program runs: {t}", .{err})
                else
                    e.results.tryReceive(e.io) catch |err| Error.panic("receiving a result failed while the program runs: {t}", .{err});
                var done = next orelse return false;
                var result = done.value catch return p.fail("{s}", .{e.message.text});
                p.received += 1;
                co.pushRef(p.responses);
                push(co, &result);
                co.rawSetIndex(-2, p.received);
                co.pop(1);
                wipe(&done.value);
                e.results.release(e.io, &done);
                return true;
            }
        };
    };
}

/// One Machine made of `machines`, a tuple of Machine types, one per chain,
/// each with a distinct `name`. Lua sees one list of operations: each
/// member's, named "<name>.<operation>" and numbered after the members
/// before it, so a Set runs any member's operation without Lua knowing
/// which chain it belongs to. Its Config holds each member's under the
/// member's name.
pub fn Set(comptime machines: anytype) type {
    const members: [machines.len]type = machines;
    for (members, 0..) |M, i| {
        checkMachine(M);
        if (!@hasDecl(M, "name")) @compileError("machine " ++ @typeName(M) ++ " in a Set needs `pub const name`");
        for (members[0..i]) |Earlier| {
            if (std.mem.eql(u8, Earlier.name, M.name)) @compileError("two machines in a Set are named " ++ M.name);
        }
        for (std.meta.tags(M.Operation), 0..) |op, index| {
            if (@backingInt(op) != index) @compileError(M.name ++ ".Operation must be numbered 0, 1, 2, ... in order");
        }
    }
    const operation_names = names: {
        var list: []const [:0]const u8 = &.{};
        for (members) |M| {
            for (std.meta.tags(M.Operation)) |op| list = list ++ .{M.name ++ "." ++ @tagName(op)};
        }
        if (list.len > 256) @compileError("a Set has more than 256 operations");
        break :names list;
    };
    const names = names: {
        var list: [members.len][]const u8 = undefined;
        for (members, &list) |M, *field_name| field_name.* = M.name;
        break :names list;
    };
    const configs = configs: {
        var list: [members.len]type = undefined;
        for (members, &list) |M, *Config| Config.* = M.Config;
        break :configs list;
    };
    const config_attrs = attrs: {
        var list: [members.len]std.builtin.Type.Struct.FieldAttributes = undefined;
        for (members, &list) |M, *attrs| attrs.* = .{ .default_value_ptr = &@as(M.Config, .{}) };
        break :attrs list;
    };

    return struct {
        machines: Machines,

        const SetMachine = @This();

        /// The members, by name.
        const Machines = @Struct(.auto, null, &names, &members, &@splat(.{}));

        pub const Config = @Struct(.auto, null, &names, &configs, &config_attrs);

        pub const Operation = @Enum(u8, .exhaustive, operation_names, &std.simd.iota(u8, operation_names.len));

        pub const static_size = size: {
            var total: usize = 0;
            for (members) |M| total += if (@hasDecl(M, "static_size")) M.static_size else 0;
            break :size total;
        };

        /// Which member runs each operation, and as which of its own.
        const routes = routes: {
            var list: [operation_names.len]struct { member: usize, index: u8 } = undefined;
            var next: usize = 0;
            for (members, 0..) |M, member| {
                for (0..std.meta.tags(M.Operation).len) |index| {
                    list[next] = .{ .member = member, .index = index };
                    next += 1;
                }
            }
            break :routes list;
        };

        fn Member(comptime op: Operation) type {
            return members[routes[@backingInt(op)].member];
        }

        /// `op` as its machine's own operation, which is numbered by order.
        fn memberOperation(comptime op: Operation) Member(op).Operation {
            return @fromBackingInt(routes[@backingInt(op)].index);
        }

        pub fn Request(comptime op: Operation) type {
            return Member(op).Request(memberOperation(op));
        }

        pub fn Result(comptime op: Operation) type {
            return Member(op).Result(memberOperation(op));
        }

        pub fn execute(set: *SetMachine, comptime op: Operation, request: *const Request(op), s: Scratch, message: *Error) Failure!Result(op) {
            return @field(set.machines, Member(op).name).execute(memberOperation(op), request, s, message);
        }

        pub fn init(set: *SetMachine, gpa: std.mem.Allocator, static: Static, io: std.Io, environ: *const std.process.Environ.Map, config: Config) Static.Error!void {
            inline for (members, 0..) |M, i| {
                errdefer inline for (members[0..i]) |Earlier| @field(set.machines, Earlier.name).deinit();
                try @field(set.machines, M.name).init(gpa, static, io, environ, @field(config, M.name));
            }
        }

        pub fn deinit(set: *SetMachine) void {
            comptime var i = members.len;
            inline while (i > 0) {
                i -= 1;
                @field(set.machines, members[i].name).deinit();
            }
        }
    };
}

fn staticFull(io: std.Io) bool {
    printError(io, "(c) error: static memory is too small", .{});
    return false;
}

/// Fail at compile time unless Machine declares what `Runtime` needs.
fn checkMachine(comptime Machine: type) void {
    const name = @typeName(Machine);
    inline for (.{ "Operation", "Request", "Result", "execute", "Config", "init", "deinit" }) |decl| {
        if (!@hasDecl(Machine, decl)) @compileError("machine " ++ name ++ " needs `pub` declaration " ++ decl);
    }
    switch (@typeInfo(Machine.Operation)) {
        .@"enum" => |info| if (info.tag_type != u8) @compileError(name ++ ".Operation must be an enum(u8)"),
        else => @compileError(name ++ ".Operation must be an enum(u8)"),
    }
    inline for (.{ "Request", "Result", "execute" }) |decl| {
        if (@typeInfo(@TypeOf(@field(Machine, decl))) != .@"fn") @compileError(name ++ "." ++ decl ++ " must be a function");
    }
    if (@typeInfo(Machine.Config) != .@"struct") @compileError(name ++ ".Config must be a struct");
    expectFn(Machine, "init", fn (*Machine, std.mem.Allocator, Static, std.Io, *const std.process.Environ.Map, Machine.Config) Static.Error!void);
    expectFn(Machine, "deinit", fn (*Machine) void);
}

fn expectFn(comptime Machine: type, comptime decl: []const u8, comptime F: type) void {
    if (@TypeOf(@field(Machine, decl)) != F)
        @compileError("machine " ++ @typeName(Machine) ++ " needs `pub fn " ++ decl ++ "` of type " ++ @typeName(F));
}

/// The smallest Machine: it proves `Runtime` depends on the contract alone.
const Echo = struct {
    pub const name = "echo";
    pub const Operation = enum(u8) { echo = 0, ping = 1 };
    pub const Config = struct {};

    pub const Text = struct {
        text: []const u8,

        pub const lua_class: codec.Class = .{ .module = "lua-lib.text", .name = "Text" };
        pub const expected = "a Text";
        pub const invalid = "invalid Text";
    };

    pub fn Request(comptime op: Operation) type {
        return switch (op) {
            .echo => Text,
            .ping => void,
        };
    }

    pub fn Result(comptime op: Operation) type {
        return switch (op) {
            .echo => []const u8,
            .ping => bool,
        };
    }

    pub fn init(_: *Echo, _: std.mem.Allocator, _: Static, _: std.Io, _: *const std.process.Environ.Map, _: Config) Static.Error!void {}
    pub fn deinit(_: *Echo) void {}

    pub fn execute(_: *Echo, comptime op: Operation, request: *const Request(op), s: Scratch, _: *Error) Failure!Result(op) {
        switch (op) {
            .echo => {
                const copy = try s.alloc(u8, request.text.len);
                @memcpy(copy, request.text);
                return copy;
            },
            .ping => return true,
        }
    }
};

test "Runtime: an operation from Lua input to Lua result" {
    const R = Runtime(Echo);
    _ = &R.run;

    const gpa = std.testing.allocator;
    const vm = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer vm.close();
    try std.testing.expect(vm.loadString("return { index = 0, data = { text = 'hi' } }") and vm.pcall(0, 1));

    var buffer: [256]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    var message: Error = .{};
    var echo: Echo = .{};
    const request = try R.read(.echo, vm, -1, .init(&scratch_owner), &message);
    var result = try R.execute(&echo, &request, .init(&scratch_owner), &message);
    R.push(vm, &result);
    try std.testing.expectEqualStrings("hi", vm.stringAt(-1).?);

    try std.testing.expectError(error.OperationFailed, R.read(.ping, vm, -2, .init(&scratch_owner), &message));
    try std.testing.expectEqualStrings("ping does not accept data", message.text);
}

/// A second machine for Set tests: it counts its runs.
const Counter = struct {
    count: i64 = 0,

    pub const name = "counter";
    pub const Operation = enum(u8) { next = 0 };
    pub const Config = struct { start: i64 = 0 };

    pub fn Request(comptime _: Operation) type {
        return void;
    }

    pub fn Result(comptime _: Operation) type {
        return i64;
    }

    pub fn init(c: *Counter, _: std.mem.Allocator, _: Static, _: std.Io, _: *const std.process.Environ.Map, config: Config) Static.Error!void {
        c.* = .{ .count = config.start };
    }

    pub fn deinit(_: *Counter) void {}

    pub fn execute(c: *Counter, comptime _: Operation, _: *const void, _: Scratch, _: *Error) Failure!i64 {
        c.count += 1;
        return c.count;
    }
};

test "Set: each operation runs on its own machine, under its machine's name" {
    const Both = Set(.{ Echo, Counter });
    const R = Runtime(Both);
    _ = &R.run;
    try std.testing.expectEqualStrings("echo.echo", @tagName(Both.Operation.@"echo.echo"));
    try std.testing.expectEqual(2, @backingInt(Both.Operation.@"counter.next"));
    try std.testing.expectEqual(i64, Both.Result(.@"counter.next"));

    var both: Both = undefined;
    const environ: std.process.Environ.Map = .init(std.testing.allocator);
    var static_owner: std.heap.FixedBufferAllocator = .init(&.{});
    try both.init(std.testing.allocator, .init(&static_owner), std.testing.io, &environ, .{ .counter = .{ .start = 40 } });
    defer both.deinit();

    var buffer: [256]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    var message: Error = .{};
    try std.testing.expectEqual(41, try both.execute(.@"counter.next", &{}, .init(&scratch_owner), &message));
    try std.testing.expect(try both.execute(.@"echo.ping", &{}, .init(&scratch_owner), &message));
    try std.testing.expectEqual(42, try both.execute(.@"counter.next", &{}, .init(&scratch_owner), &message));
}
