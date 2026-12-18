//! Runs program.lua, and the windows it opens, against a Machine, usually a
//! `Set` of one Machine per chain.
//!
//! Lua asks the kernel for work by yielding one table at a time from a
//! coroutine (see lua-lib/ops.lua and lua-lib/ui/window.lua):
//!
//! - an Op is sent, and its response is passed back to Lua as the result of
//!   `coroutine.yield`;
//! - `{ async = op }` sends the Op and passes back a promise,
//!   `{ promise = n }`, without waiting for it; with `tag`, its response
//!   comes back later as an event `{ kind = "op", id = tag, value = ... }`
//!   instead (a window's effect);
//! - a promise waits for its Op and passes back that response;
//! - `{ open = path, props = table }` opens the window file at `path`;
//! - `{ close = true }`, from a window, closes it.
//!
//! Threads share the work, each with one job:
//!
//! - the main thread is the UI (kernel/ui): it draws windows and reads
//!   input, as some systems require of the main thread;
//! - the program thread runs program.lua's `main`;
//! - each window runs on its own thread, in its slot's Lua state, made at
//!   startup like every Lua state, with globals of its own;
//! - the op thread runs every Op on the Machine, one at a time.
//!
//! Each Lua state talks to the op thread over its own lane: a `requests`
//! channel of Ops read out of Lua (kernel/lua/codec.zig) and a `results`
//! channel of their outcomes. The op thread takes Ops from the lanes in
//! turn, so each lane's Ops run in its send order. Only the op thread
//! touches the Machine, and only a Lua state's own thread touches it.
//!
//! Every failure is a Diagnostic (kernel/Diagnostic.zig) recorded in the
//! run's Outcome. Today every failure is fatal: bad Op data, a failed Op or
//! a Lua error stops the whole run, and no later Op runs. Ops still queued
//! when `main` returns, or a window closes, run before it ends.

const std = @import("std");
const codec = @import("lua/codec.zig");
const datastruct = @import("datastruct/main.zig");
const lua = @import("lua/main.zig");
const ui = @import("ui/main.zig");

const Diagnostic = @import("Diagnostic.zig");
const Lua = lua.Lua;
const Scratch = @import("Scratch.zig");
const Signal = datastruct.Signal;
const Static = @import("Static.zig");

const program_path = "program.lua";

/// Each Lua state copies its Ops out of Lua into this ring of its lane, and
/// the op thread frees each copy once the Op has run.
const request_ring_size = 1024 * 1024;

/// The op thread runs each Op in a frame of this ring (its working memory
/// and reply), and the Lua state frees it once the result is in Lua.
const result_ring_size = 3 * 1024 * 1024;

/// How many Ops one Lua state can have sent and not yet back in Lua.
const max_pending = 64;

/// The most UI events a window hands its `update` at once.
const max_batch = 64;

/// What operations fail with: a Diagnostic, or scratch memory running out.
pub const Error = Diagnostic.Error || Scratch.Error;

/// The runtime for one Machine and one UI Backend. A Machine is a type that
/// owns the operations' state and services, and declares
///
/// - `Operation`, an enum(u8) of its operations, valued by dispatch index
///   (in a Set's member, by order from 0);
/// - `fn Request(comptime Operation) type` and `fn Result(comptime
///   Operation) type`, each operation's input and result, which
///   kernel/lua/codec.zig reads from and pushes to Lua;
/// - `fn execute(*Machine, comptime op: Operation, *const Request(op),
///   Scratch, *Diagnostic) Error!Result(op)`, which runs one;
/// - `Config`, its settings from config.lua, a struct whose fields all have
///   defaults (see `codec.readConfig`);
/// - `fn init(*Machine, std.mem.Allocator, Static, std.Io, *const
///   std.process.Environ.Map, Config) Static.Error!void` and `fn
///   deinit(*Machine) void`.
///
/// Optionally, `static_size: usize`, the most Static memory `init` takes
/// (default 0). A Set's member also declares `name`, a string. The Backend is described in
/// kernel/ui/main.zig.
pub fn Runtime(comptime Machine: type, comptime Backend: type) type {
    comptime checkMachine(Machine);
    return struct {
        pub const Operation = Machine.Operation;

        /// An Op read out of Lua, its input already checked: one field per
        /// operation. Slices point into the request frame.
        pub const Request = Union(Machine.Request);

        /// What an Op returned. Slices point into its scratch, the result frame.
        pub const Result = Union(Machine.Result);

        const Requests = datastruct.Channel(Request);
        const Results = datastruct.Channel(Error!Result);

        const Ui = ui.Thread(Backend);
        pub const UiConfig = Ui.Config;

        /// The program's lane, then one per window slot.
        const lane_count = 1 + ui.max_windows;

        /// The static region, reserved in the program image (.bss). Pages
        /// that are never touched cost nothing.
        const static_size = lane_count * (request_ring_size + result_ring_size + 2 * max_pending * @sizeOf(Results.Item)) +
            (if (@hasDecl(Machine, "static_size")) Machine.static_size else 0) +
            Ui.static_size + ui.max_windows * @sizeOf(ui.View.Builder) + 64 * 1024;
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
        fn read(op: Operation, co: Lua, index: c_int, s: Scratch, message: *Diagnostic) Error!Request {
            return switch (op) {
                inline else => |tag| @unionInit(Request, @tagName(tag), try codec.read(Machine.Request(tag), @tagName(tag), co, index, s, message)),
            };
        }

        fn execute(machine: *Machine, request: *const Request, s: Scratch, message: *Diagnostic) Error!Result {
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

        /// One Lua state's channels to the op thread.
        const Lane = struct {
            requests: Requests,
            results: Results,
            /// Woken when a result is sent on this lane.
            consumer: *Signal,
        };

        /// What every thread of one run shares.
        const Shared = struct {
            io: std.Io,
            outcome: Diagnostic.Outcome = .{},
            machine: *Machine,
            lanes: [lane_count]Lane,
            /// Wakes the op thread: an Op on any lane, or the end.
            op_signal: Signal = .{},
            /// Set when every Lua state is done: the op thread may end.
            ops_done: std.atomic.Value(bool) = .init(false),
            program_done: std.atomic.Value(bool) = .init(false),
            /// The program's lane wakes nobody: its thread waits on the channel.
            program_signal: Signal = .{},
            ui: *Ui,
            /// Each window slot's Lua state, made at startup. The windows
            /// a slot runs one after another share it, each file in its
            /// own environment.
            vms: *const [ui.max_windows]Lua,

            /// Record a failure and stop the run.
            fn fail(s: *Shared, d: *const Diagnostic) void {
                if (s.outcome.record(d)) s.stop();
            }

            /// Wake every thread so that it sees the run stopped. Channels
            /// close, so a thread waiting on one returns.
            fn stop(s: *Shared) void {
                for (&s.lanes) |*lane| {
                    lane.requests.close(s.io);
                    lane.results.close(s.io);
                }
                s.op_signal.notify(s.io);
                s.ui.signal.notify(s.io);
                for (s.ui.windows) |*w| w.signal.notify(s.io);
            }
        };

        /// Run program.lua; false if loading it, an operation, a window or
        /// main fails.
        pub fn run(io: std.Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, config: Machine.Config, ui_config: UiConfig) bool {
            const vm = Lua.init(&gpa) orelse {
                Diagnostic.print(io, "failed to create a Lua state", .{});
                return false;
            };
            defer vm.close();
            vm.openLibs();
            var vms: [ui.max_windows]Lua = undefined;
            for (&vms, 0..) |*window_vm, i| {
                window_vm.* = Lua.init(&gpa) orelse {
                    for (vms[0..i]) |made| made.close();
                    Diagnostic.print(io, "failed to create a Lua state", .{});
                    return false;
                };
                window_vm.openLibs();
            }
            defer for (vms) |window_vm| window_vm.close();

            const co = vm.newThread();
            if (!co.loadFile(program_path)) {
                Diagnostic.print(io, "failed to load {s}: {s}", .{ program_path, co.toString(-1) orelse "(null)" });
                return false;
            }
            if (!co.pcall(0, 1)) {
                Diagnostic.print(io, "failed to run {s}: {s}", .{ program_path, co.toString(-1) orelse "(null)" });
                return false;
            }
            // lua_stack = [{main}]
            if (!co.isTable(-1)) {
                Diagnostic.print(io, "{s} must return a table", .{program_path});
                return false;
            }
            _ = co.getField(-1, "main");
            co.remove(-2);
            // lua_stack = [main]
            if (!co.isFunction(-1)) {
                Diagnostic.print(io, "{s} must return a table containing 'main = function() ... end'", .{program_path});
                return false;
            }

            // Everything sized once comes from static memory, before the first Op.
            var static_owner: std.heap.FixedBufferAllocator = .init(&static_region);
            const static: Static = .init(&static_owner);
            var machine: Machine = undefined;
            machine.init(gpa, static, io, environ, config) catch return staticFull(io);
            defer machine.deinit();

            var the_ui: Ui = undefined;
            the_ui.init(static, io, ui_config) catch return staticFull(io);
            defer the_ui.deinit();

            var shared: Shared = .{
                .io = io,
                .machine = &machine,
                .lanes = undefined,
                .ui = &the_ui,
                .vms = &vms,
            };
            var items: [lane_count]struct { requests: []Requests.Item, results: []Results.Item } = undefined;
            for (&shared.lanes, &items, 0..) |*lane, *item, i| {
                const requests = static.alloc(Requests.Item, max_pending) catch return staticFull(io);
                const results = static.alloc(Results.Item, max_pending) catch return staticFull(io);
                item.* = .{ .requests = requests, .results = results };
                lane.* = .{
                    .requests = .init(static.alignedAlloc(u8, datastruct.Ring.alignment, request_ring_size) catch return staticFull(io), requests),
                    .results = .init(static.alignedAlloc(u8, datastruct.Ring.alignment, result_ring_size) catch return staticFull(io), results),
                    .consumer = if (i == 0) &shared.program_signal else &the_ui.windows[i - 1].signal,
                };
            }
            // Requests and results can hold private keys.
            defer for (&items) |*item| {
                std.crypto.secureZero(u8, std.mem.sliceAsBytes(item.requests));
                std.crypto.secureZero(u8, std.mem.sliceAsBytes(item.results));
            };

            var op_thread = io.concurrent(opLoop, .{&shared}) catch {
                Diagnostic.print(io, "failed to start the op thread", .{});
                return false;
            };
            var client: Client = .init(&shared, vm, &shared.lanes[0], null);
            var program_thread = io.concurrent(programMain, .{ &shared, &client, co }) catch {
                Diagnostic.print(io, "failed to start the program thread", .{});
                shared.ops_done.store(true, .release);
                shared.op_signal.notify(io);
                op_thread.await(io);
                return false;
            };

            the_ui.run(&shared, windowMain, &shared.program_done, &shared.outcome);

            program_thread.await(io);
            shared.ops_done.store(true, .release);
            shared.op_signal.notify(io);
            op_thread.await(io);
            return shared.outcome.finish(io);
        }

        /// The program thread: run main, then wait for its queued Ops.
        fn programMain(s: *Shared, client: *Client, co: Lua) void {
            defer {
                s.program_done.store(true, .release);
                s.ui.signal.notify(s.io);
            }
            _ = client.drive(co, 0) catch return;
            client.drain() catch return;
        }

        /// The op thread: the only code that touches the Machine. It takes
        /// one Op at a time from the lanes in turn, until every Lua state is
        /// done or an Op fails.
        fn opLoop(s: *Shared) void {
            const io = s.io;
            var message: Diagnostic = .{};
            var next: usize = 0;
            while (true) {
                const seen = s.op_signal.seen();
                if (s.outcome.isStopped()) return;
                var ran = false;
                for (0..lane_count) |k| {
                    const index = (next + k) % lane_count;
                    const lane = &s.lanes[index];
                    var request = (lane.requests.tryReceive(io) catch continue) orelse continue;
                    defer wipe(&request.value);
                    var frame = lane.results.begin(io) catch return;
                    const outcome = execute(s.machine, &request.value, .init(&frame.bump), &message) catch |err| switch (err) {
                        error.ScratchFull => message.fail("{t} needs more than {d} KiB of scratch memory", .{ request.value, lane.results.ring.frame_size >> 10 }),
                        else => |other| other,
                    };
                    lane.requests.release(io, &request);
                    // A failed Op stops the run: nothing after it runs.
                    _ = outcome catch {
                        s.fail(&message);
                        return;
                    };
                    lane.results.send(io, &frame, outcome) catch return;
                    lane.consumer.notify(io);
                    next = index + 1;
                    ran = true;
                    break;
                }
                if (ran) continue;
                if (s.ops_done.load(.acquire)) return;
                s.op_signal.wait(io, seen);
            }
        }

        const Stop = error{Stop};

        /// One Lua state's side of its lane: it resumes coroutines, sends
        /// the Ops they yield, and moves results back into Lua. A promise
        /// is the position of its Op in this lane's send order, from 1.
        const Client = struct {
            s: *Shared,
            vm: Lua,
            lane: *Lane,
            /// The window this state runs, or null for the program.
            window: ?*ui.Window,
            /// Registry references: responses main has not taken yet, by
            /// promise; the tags of Ops sent as effects, by promise; and
            /// the effects' responses, as a list of events.
            responses: c_int,
            tags: c_int,
            effects: c_int,
            effect_count: lua.Integer = 0,
            sent: lua.Integer = 0,
            received: lua.Integer = 0,
            /// The window asked to close.
            closing: bool = false,
            message: Diagnostic = .{},

            fn init(s: *Shared, vm: Lua, lane: *Lane, window: ?*ui.Window) Client {
                vm.createTable(0, 0);
                const responses = vm.ref();
                vm.createTable(0, 0);
                const tags = vm.ref();
                vm.createTable(0, 0);
                const effects = vm.ref();
                return .{ .s = s, .vm = vm, .lane = lane, .window = window, .responses = responses, .tags = tags, .effects = effects };
            }

            fn deinit(c: *Client) void {
                c.vm.unref(c.responses);
                c.vm.unref(c.tags);
                c.vm.unref(c.effects);
            }

            /// Stop the run with this message.
            fn fail(c: *Client, comptime format: []const u8, args: anytype) Stop {
                c.message.set(format, args);
                c.s.fail(&c.message);
                return error.Stop;
            }

            /// Stop the run with the message already in `message`.
            fn failed(c: *Client) Stop {
                c.s.fail(&c.message);
                return error.Stop;
            }

            /// Resume `co` with the `nargs` values on its stack until it
            /// returns, handling what it yields. Returns how many values it
            /// returned, left on its stack.
            fn drive(c: *Client, co: Lua, nargs: c_int) Stop!c_int {
                var n = nargs;
                while (true) {
                    var nresults: c_int = 0;
                    switch (co.@"resume"(n, &nresults)) {
                        .ok => return nresults,
                        .yield => {
                            if (nresults != 1) return c.fail("unexpected number of yielded values: {d}", .{nresults});
                            try c.yielded(co);
                            n = 1;
                        },
                        else => return c.fail("{s}", .{co.toString(-1) orelse "a Lua error that is not a string"}),
                    }
                }
            }

            /// Wait for every Op sent so far.
            fn drain(c: *Client) Stop!void {
                while (c.received < c.sent) _ = try c.collect(true);
            }

            /// Handle the table `co` yielded, on top of its stack, and
            /// replace it with what the coroutine receives.
            fn yielded(c: *Client, co: Lua) Stop!void {
                if (!co.isTable(-1)) return c.fail("yielded value must be a table", .{});
                if (co.rawGetField(-1, "async") != .nil) {
                    // lua_stack = [yielded, operation]
                    if (!co.isTable(-1)) return c.fail("async value must be a table", .{});
                    try c.send(co);
                    co.pop(1);
                    if (co.rawGetField(-1, "tag") != .nil) {
                        // An effect: its response comes back as an event.
                        c.vm.pushRef(c.tags);
                        co.xmove(c.vm, 1);
                        c.vm.rawSetIndex(-2, c.sent);
                        c.vm.pop(1);
                        co.pushNil();
                        co.replace(-2);
                        return;
                    }
                    co.pop(1);
                    co.createTable(0, 1);
                    co.pushInteger(c.sent);
                    co.setField(-2, "promise");
                    co.replace(-2);
                    return;
                }
                co.pop(1);
                if (co.rawGetField(-1, "promise") != .nil) {
                    // lua_stack = [promise, n]
                    const n = if (co.isInteger(-1)) co.toInteger(-1).? else return c.fail("promise value must be an integer", .{});
                    co.pop(1);
                    if (n < 1 or n > c.sent) return c.fail("unknown promise", .{});
                    return c.take(co, n);
                }
                co.pop(1);
                if (co.rawGetField(-1, "open") != .nil) {
                    try c.open(co);
                    co.pop(1);
                    co.pushBoolean(true);
                    co.replace(-2);
                    return;
                }
                co.pop(1);
                if (co.rawGetField(-1, "close") != .nil) {
                    co.pop(1);
                    if (c.window == null) return c.fail("only a window can close itself", .{});
                    c.closing = true;
                    co.pushNil();
                    co.replace(-2);
                    return;
                }
                co.pop(1);
                // An Op sent without async: wait for it at once.
                try c.send(co);
                return c.take(co, c.sent);
            }

            /// Open the window file named by the yielded table's `open`,
            /// on top of the stack, with its `props`.
            fn open(c: *Client, co: Lua) Stop!void {
                const path = co.stringAt(-1) orelse return c.fail("open value must be the path of a window file", .{});
                const w = c.s.ui.request(path) orelse return c.fail("cannot open {s}: {d} windows are open, or its path is too long", .{ path, ui.max_windows });
                _ = co.rawGetField(-2, "props");
                defer co.pop(1);
                w.writeProps(co, -1, &c.message) catch {
                    w.state.store(.free, .release);
                    return c.failed();
                };
                c.s.ui.submit(w);
            }

            /// The operation of the Op table at `index`.
            fn operation(c: *Client, co: Lua, index: c_int) Stop!Operation {
                _ = co.getField(index, "index");
                defer co.pop(1);
                const value = if (co.isInteger(-1)) co.toInteger(-1).? else return c.fail("Op.index must be an integer", .{});
                return std.enums.fromInt(Operation, value) orelse c.fail("unknown operation index", .{});
            }

            /// Read the Op table on top of the stack and queue it, leaving
            /// the stack as it was.
            fn send(c: *Client, co: Lua) Stop!void {
                const io = c.s.io;
                const lane = c.lane;
                const op = try c.operation(co, -1);
                // Collect what is done, so that a failed Op stops the program here.
                while (try c.collect(false)) {}
                // Wait for room for the request.
                var frame = while (true) {
                    if (c.sent - c.received < max_pending) if (lane.requests.tryBegin()) |frame| break frame;
                    _ = try c.collect(true);
                };
                var request = read(op, co, -1, .init(&frame.bump), &c.message) catch |err| return switch (err) {
                    error.Failed => c.failed(),
                    error.ScratchFull => c.fail("{t} needs more than {d} KiB of scratch memory", .{ op, lane.requests.ring.frame_size >> 10 }),
                };
                defer wipe(&request);
                lane.requests.send(io, &frame, request) catch return c.fail("the op thread stopped", .{});
                c.sent += 1;
                c.s.op_signal.notify(io);
            }

            /// Push the response to promise `n`, after waiting for it, in
            /// place of the value on top of the stack. A promise resolves once.
            fn take(c: *Client, co: Lua, n: lua.Integer) Stop!void {
                while (c.received < n) _ = try c.collect(true);
                c.vm.pushRef(c.responses);
                if (c.vm.rawGetIndex(-1, n) == .nil) return c.fail("promise already resolved, or sent as an effect", .{});
                // vm stack = [responses, response]
                c.vm.pushNil();
                c.vm.rawSetIndex(-3, n);
                c.vm.xmove(co, 1);
                c.vm.pop(1);
                co.replace(-2);
            }

            /// Move the next finished Op's response into Lua and free its
            /// frame, waiting for it if `wait`. Returns false when none was
            /// ready. A failed Op has stopped the run.
            fn collect(c: *Client, wait: bool) Stop!bool {
                const io = c.s.io;
                const lane = c.lane;
                const next: ?Results.Item = if (wait)
                    lane.results.receive(io) catch return c.fail("the op thread stopped", .{})
                else
                    lane.results.tryReceive(io) catch return c.fail("the op thread stopped", .{});
                var done = next orelse return false;
                var result = done.value catch return c.fail("the op thread stopped", .{});
                c.received += 1;
                const vm = c.vm;
                vm.pushRef(c.tags);
                if (vm.rawGetIndex(-1, c.received) == .nil) {
                    vm.pop(2);
                    vm.pushRef(c.responses);
                    push(vm, &result);
                    vm.rawSetIndex(-2, c.received);
                    vm.pop(1);
                } else {
                    // vm stack = [tags, tag]: an effect's response becomes an event.
                    vm.pushNil();
                    vm.rawSetIndex(-3, c.received);
                    vm.pushRef(c.effects);
                    vm.createTable(0, 3);
                    vm.pushString("op");
                    vm.setField(-2, "kind");
                    vm.pushValue(-3);
                    vm.setField(-2, "id");
                    push(vm, &result);
                    vm.setField(-2, "value");
                    c.effect_count += 1;
                    vm.rawSetIndex(-2, c.effect_count);
                    vm.pop(3);
                }
                wipe(&done.value);
                lane.results.release(io, &done);
                return true;
            }
        };

        /// A window's Lua thread: load its file, then run `init`, `view`
        /// and, for each batch of events, `update` and `view`.
        fn windowMain(s: *Shared, slot: u32) void {
            const w = &s.ui.windows[slot];
            w.state.store(.starting, .release);
            defer {
                w.state.store(.finished, .release);
                s.ui.signal.notify(s.io);
            }
            const vm = s.vms[slot];
            var client: Client = .init(s, vm, &s.lanes[1 + slot], w);
            runWindow(&client, w) catch {};
            // Whatever happens, its Ops are back before its lane is reused.
            if (!s.outcome.isStopped()) client.drain() catch {};
            // The next window in this slot starts with nothing of this one.
            client.deinit();
            vm.setTop(0);
            vm.collect();
        }

        /// The window file's table and its state, as registry references.
        const Refs = struct { window: c_int, state: c_int };

        fn runWindow(c: *Client, w: *ui.Window) Stop!void {
            const vm = c.vm;
            var path_z: [513]u8 = undefined;
            @memcpy(path_z[0..w.path_len], w.path[0..w.path_len]);
            path_z[w.path_len] = 0;
            const path = path_z[0..w.path_len :0];

            const co = vm.newThread();
            const keep = vm.ref();
            defer vm.unref(keep);
            if (!co.loadFile(path)) return c.fail("failed to load window {s}: {s}", .{ path, co.toString(-1) orelse "(null)" });
            // Its globals are its own: _ENV is a new table that reads
            // through to the state's globals.
            co.createTable(0, 0);
            co.createTable(0, 1);
            _ = co.getGlobal("_G");
            co.setField(-2, "__index");
            co.setMetatable(-2);
            _ = co.setUpvalue(-2, 1);
            if (try c.drive(co, 0) < 1 or !co.isTable(-1)) return c.fail("window {s} must return a table", .{path});
            co.xmove(vm, 1);
            const window_ref = vm.ref();
            defer vm.unref(window_ref);
            vm.pushRef(window_ref);
            inline for (.{ "update", "view" }) |name| {
                if (vm.getField(-1, name) != .function) return c.fail("window {s} must have a function {s}", .{ path, name });
                vm.pop(1);
            }
            switch (vm.getField(-1, "title")) {
                .string => {
                    const title = vm.stringAt(-1).?;
                    w.title_len = @intCast(@min(title.len, w.title.len));
                    @memcpy(w.title[0..w.title_len], title[0..w.title_len]);
                },
                else => return c.fail("window {s} must have a title string", .{path}),
            }
            vm.pop(1);
            inline for (.{ "width", "height" }) |name| {
                if (vm.getField(-1, name) == .number) @field(w, name) = @floatCast(std.math.clamp(vm.toNumber(-1).?, 120, 8192));
                vm.pop(1);
            }

            // state = init(props), or the props without an init.
            const has_init = vm.getField(-1, "init") == .function;
            vm.pop(2);
            var state_ref: c_int = undefined;
            if (has_init) {
                const f = vm.newThread();
                vm.pushRef(window_ref);
                _ = vm.getField(-1, "init");
                w.pushProps(vm);
                vm.xmove(f, 2);
                vm.pop(1);
                const n = try c.drive(f, 1);
                if (n == 0) f.pushNil() else if (n > 1) f.pop(n - 1);
                f.xmove(vm, 1);
                state_ref = vm.ref();
                vm.pop(1);
            } else {
                w.pushProps(vm);
                state_ref = vm.ref();
            }
            defer vm.unref(state_ref);
            const refs: Refs = .{ .window = window_ref, .state = state_ref };
            try render(c, w, refs);
            w.state.store(.open, .release);
            c.s.ui.signal.notify(c.s.io);

            var batch: [max_batch]ui.Window.Event = undefined;
            var handled: u32 = 0;
            while (true) {
                const seen = w.signal.seen();
                if (c.s.outcome.isStopped()) return error.Stop;
                const events = w.takeEvents(c.s.io, &batch);
                while (try c.collect(false)) {}
                if (events.len == 0 and c.effect_count == 0) {
                    if (c.closing) return;
                    if (c.received == c.sent) w.markIdle(handled);
                    w.signal.wait(c.s.io, seen);
                    continue;
                }
                handled += @intCast(events.len);
                var close = false;
                for (events) |*e| close = close or e.kind == .close;
                try update(c, refs, events);
                if (close or c.closing) return;
                try render(c, w, refs);
            }
        }

        /// state = update(state, events, fx), events being `ui_events`
        /// then the effects' responses.
        fn update(c: *Client, refs: Refs, ui_events: []const ui.Window.Event) Stop!void {
            const vm = c.vm;
            const f = vm.newThread();
            vm.pushRef(refs.window);
            _ = vm.getField(-1, "update");
            vm.pushRef(refs.state);
            // The events, as a list of tables.
            vm.createTable(@intCast(ui_events.len + @as(usize, @intCast(c.effect_count))), 0);
            var n: lua.Integer = 0;
            for (ui_events) |*e| {
                n += 1;
                vm.createTable(0, 4);
                vm.pushString(@tagName(e.kind));
                vm.setField(-2, "kind");
                if (e.id_len != 0) {
                    vm.pushString(e.id[0..e.id_len]);
                    vm.setField(-2, "id");
                }
                if (e.index != 0) {
                    vm.pushInteger(e.index);
                    vm.setField(-2, "index");
                }
                switch (e.value) {
                    .none => {},
                    .text => vm.pushString(e.text[0..e.text_len]),
                    .true => vm.pushBoolean(true),
                    .false => vm.pushBoolean(false),
                }
                if (e.value != .none) vm.setField(-2, "value");
                vm.rawSetIndex(-2, n);
            }
            vm.pushRef(c.effects);
            var i: lua.Integer = 1;
            while (i <= c.effect_count) : (i += 1) {
                _ = vm.rawGetIndex(-1, i);
                n += 1;
                vm.rawSetIndex(-3, n);
            }
            vm.pop(1);
            vm.createTable(0, 0);
            vm.rawSetRef(c.effects);
            c.effect_count = 0;
            // fx
            if (!vm.checkStack(4)) return c.fail("Lua stack overflow", .{});
            _ = vm.getGlobal("require");
            vm.pushString("lua-lib.ui.window");
            if (!vm.pcall(1, 1)) return c.fail("{s}", .{vm.toString(-1) orelse "cannot load lua-lib.ui.window"});
            _ = vm.getField(-1, "fx");
            vm.remove(-2);
            // vm stack = [window, update, state, events, fx]
            vm.xmove(f, 4);
            vm.pop(1);
            const results = try c.drive(f, 3);
            if (results == 0) return c.fail("update must return the new state", .{});
            if (results > 1) f.pop(results - 1);
            f.xmove(vm, 1);
            vm.rawSetRef(refs.state);
            vm.pop(1);
        }

        /// Run `view(state)` and publish the Frame it fills.
        fn render(c: *Client, w: *ui.Window, refs: Refs) Stop!void {
            const vm = c.vm;
            const f = vm.newThread();
            vm.pushRef(refs.window);
            _ = vm.getField(-1, "view");
            vm.pushRef(refs.state);
            vm.xmove(f, 2);
            vm.pop(1);
            defer vm.pop(1);
            const n = try c.drive(f, 1);
            if (n < 2) return c.fail("view must return a compiled view and its values: return my_view(values)", .{});
            const frame = ui.View.apply(f, -n, -n + 1, w.backBuffer(), &c.message) catch return c.failed();
            // An equal Frame changes nothing on screen: keep the one shown.
            if (w.published_hash == frame.hash) return;
            w.published_hash = frame.hash;
            w.publish();
        }
    };
}

/// Print the failure of a static allocation.
fn staticFull(io: std.Io) bool {
    Diagnostic.print(io, "static memory is too small", .{});
    return false;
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

        pub fn execute(set: *SetMachine, comptime op: Operation, request: *const Request(op), s: Scratch, message: *Diagnostic) Error!Result(op) {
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

    pub fn execute(_: *Echo, comptime op: Operation, request: *const Request(op), s: Scratch, _: *Diagnostic) Error!Result(op) {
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
    const R = Runtime(Echo, ui.Headless);
    _ = &R.run;

    const gpa = std.testing.allocator;
    const vm = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer vm.close();
    try std.testing.expect(vm.loadString("return { index = 0, data = { text = 'hi' } }") and vm.pcall(0, 1));

    var buffer: [256]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    var message: Diagnostic = .{};
    var echo: Echo = .{};
    const request = try R.read(.echo, vm, -1, .init(&scratch_owner), &message);
    var result = try R.execute(&echo, &request, .init(&scratch_owner), &message);
    R.push(vm, &result);
    try std.testing.expectEqualStrings("hi", vm.stringAt(-1).?);

    try std.testing.expectError(error.Failed, R.read(.ping, vm, -2, .init(&scratch_owner), &message));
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

    pub fn execute(c: *Counter, comptime _: Operation, _: *const void, _: Scratch, _: *Diagnostic) Error!i64 {
        c.count += 1;
        return c.count;
    }
};

test "Set: each operation runs on its own machine, under its machine's name" {
    const Both = Set(.{ Echo, Counter });
    const R = Runtime(Both, ui.Headless);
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
    var message: Diagnostic = .{};
    try std.testing.expectEqual(41, try both.execute(.@"counter.next", &{}, .init(&scratch_owner), &message));
    try std.testing.expect(try both.execute(.@"echo.ping", &{}, .init(&scratch_owner), &message));
    try std.testing.expectEqual(42, try both.execute(.@"counter.next", &{}, .init(&scratch_owner), &message));
}
