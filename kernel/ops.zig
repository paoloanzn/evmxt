//! This file defines (1) what the kernel does for each operation (Op) that
//! program.lua sends, (2) the State that Ops share, such as the active
//! wallet and the chain ID, and (3) the functions that move an Op and its
//! result between the kernel's two threads.
//!
//! The main thread runs the Lua code. When program.lua yields an Op, the
//! main thread copies it out of Lua and passes it to the execution thread,
//! so the Lua code can go on running. The execution thread is the one that
//! actually executes the Ops, one at a time and in the order they were
//! sent, and passes each result back to the main thread, which hands it to
//! Lua. Only the execution thread touches the State, the node (RPC) and the
//! keys, and only the main thread touches Lua (see kernel/runtime.zig).
//!
//! So every Op goes through three functions:
//! - `copy`, on the main thread, reads the Op's data from Lua, checks it and
//!   stores it in a Request. Bad data stops the program here.
//! - `run`, on the execution thread, executes the Request and returns a
//!   Result: the string, integer, boolean or wallet table Lua receives.
//! - `push`, on the main thread, gives the Result to Lua.
//!
//! To add an operation:
//! 1. Add it to Op in kernel/protocol.zig with the next index, and say in
//!    `payload` what data Lua passes with it: none, a string, a Call or a
//!    Gas object. `zig build` then adds it to lua-lib/protocol.lua.
//! 2. Add a struct with the same name to `handlers` below. The kernel does
//!    not compile until it exists. The struct has:
//!    - `Data`, the type the Op's data is stored in on its way to the
//!      execution thread.
//!    - `copy(co, scratch, diag)`, which reads the data from the top of the
//!      Lua stack (index -1) and returns it as `Data`. It is the only part
//!      of an Op that can read Lua, and it must leave the stack unchanged.
//!    - `run(ctx, data)`, which executes the Op. `ctx` holds everything it
//!      can use: ctx.state, ctx.rpc to call the node (through `request`),
//!      ctx.scratch for memory, freed after the Op, and ctx.diag.fail to
//!      stop with an error message.
//!
//!    An Op that takes no data has no `Data` and no `copy`. It has `no_data`
//!    instead: the error message printed after the Op's name when Lua passes
//!    data anyway, as in "wallet_create does not accept data".
//!
//! Usage: an Op that takes a contract address and returns the code stored
//! there. In kernel/protocol.zig, add `get_code = 8` to Op and `.get_code`
//! to the Ops whose payload is `.string`. Then add to `handlers`:
//!
//!     pub const get_code = struct {
//!         pub const Data = eth.Address;
//!
//!         pub fn copy(co: Lua, _: Scratch, diag: *Diag) Error!Data {
//!             const text = co.stringAt(-1) orelse "";
//!             return hex.parseFixed(20, text) orelse
//!                 return diag.fail("get_code requires an address", .{});
//!         }
//!
//!         pub fn run(ctx: Ctx, address: *const Data) Error!Result {
//!             const text = hex.encode(20, address);
//!             const params = .{ @as([]const u8, &text), "latest" };
//!             const code = try request(ctx, "eth_getCode", params,
//!                 "eth_getCode RPC request failed");
//!             return .{ .string = code };
//!         }
//!     };
//!
//! Lua can then send it:
//!
//!     local code = send_op(Op.new("get_code", token_address))

const std = @import("std");
const crypto = @import("crypto.zig");
const eth = @import("eth.zig");
const hex = @import("hex.zig");
const lua = @import("lua.zig");
const lua_abi = @import("lua_abi.zig");
const mem = @import("mem.zig");
const rpc = @import("rpc.zig");
const tx = @import("tx.zig");

const Lua = lua.Lua;
const Scratch = mem.Scratch;

pub const Op = @import("protocol.zig").Op;

pub const Wallet = struct {
    key: eth.PrivateKey,
    address: eth.Address,
};

pub const Gas = struct {
    limit: u64,
    max_priority_fee: eth.Wei,
    max_fee: eth.Wei,
};

/// What earlier operations set up for later ones.
pub const State = struct {
    wallet: ?Wallet = null,
    chain_id: ?u64 = null,
    nonce: ?u64 = null,
    gas: ?Gas = null,

    pub fn deinit(state: *State) void {
        if (state.wallet) |*wallet| wallet.key.wipe();
    }
};

/// The message of a failed operation, printed as "(c) error: <message>".
pub const Diag = struct {
    buffer: [2048]u8 = undefined,
    message: []const u8 = "",

    pub const Failure = error{OperationFailed};

    /// Record the message (truncated to the buffer) and return the error.
    pub fn fail(diag: *Diag, comptime format: []const u8, args: anytype) Failure {
        var writer: std.Io.Writer = .fixed(&diag.buffer);
        writer.print(format, args) catch {};
        diag.message = writer.buffered();
        return error.OperationFailed;
    }
};

/// Everything an operation can touch. Only the execution thread holds one.
pub const Ctx = struct {
    io: std.Io,
    secp: crypto.Secp256k1,
    state: *State,
    rpc: *rpc.Client,
    scratch: Scratch,
    diag: *Diag,
};

pub const Error = Diag.Failure || Scratch.Error;

/// An Op copied out of Lua, with its data already checked: one field per Op,
/// holding its block's `Data`. Slices point into the scratch given to `copy`.
pub const Request = Request: {
    const tags = std.meta.tags(Op);
    var names: [tags.len][]const u8 = undefined;
    var types: [tags.len]type = undefined;
    for (tags, &names, &types) |op, *name, *T| {
        name.* = @tagName(op);
        T.* = DataOf(op);
    }
    break :Request @Union(.auto, Op, &names, &types, &@splat(.{}));
};

/// Wipe a Request, which can hold a private key.
pub fn wipe(r: *Request) void {
    std.crypto.secureZero(u8, std.mem.asBytes(r));
}

const ContractCall = struct {
    to: eth.Address,
    calldata: []const u8,
};

/// What an operation hands back to Lua. Slices point into the op's scratch.
pub const Result = union(enum) {
    string: []const u8,
    integer: lua.Integer,
    boolean: bool,
    wallet: NewWallet,
};

/// wallet_create's result, as lowercase 0x hex strings.
pub const NewWallet = struct {
    private_key: hex.Hex(32),
    public_key: hex.Hex(64),
    address: hex.Hex(20),
};

// Main thread: copying Ops out of Lua and their results into it.

/// Read and check the Op on the stack as [operation, index, data], leaving
/// the stack as it was.
pub fn copy(op: Op, co: Lua, s: Scratch, diag: *Diag) Error!Request {
    return switch (op) {
        inline else => |tag| @unionInit(Request, @tagName(tag), try copyData(tag, co, s, diag)),
    };
}

/// The block's `copy`, or for an Op without data, a check that there is none.
fn copyData(comptime op: Op, co: Lua, s: Scratch, diag: *Diag) Error!DataOf(op) {
    const h = handler(op);
    if (@hasDecl(h, "copy")) return h.copy(co, s, diag);
    if (!co.isNil(-1)) return diag.fail("{t} " ++ h.no_data, .{op});
}

/// Push a Result as the Op's response, wiping the private key it may hold.
pub fn push(co: Lua, result: *Result) void {
    switch (result.*) {
        .string => |bytes| co.pushString(bytes),
        .integer => |value| co.pushInteger(value),
        .boolean => |value| co.pushBoolean(value),
        .wallet => |*wallet| {
            co.createTable(0, 3);
            co.pushString(&wallet.private_key);
            co.setField(-2, "private_key");
            co.pushString(&wallet.public_key);
            co.setField(-2, "public_key");
            co.pushString(&wallet.address);
            co.setField(-2, "address");
            std.crypto.secureZero(u8, &wallet.private_key);
        },
    }
}

// Execution thread: running Requests.

pub fn run(r: *const Request, ctx: Ctx) Error!Result {
    return switch (r.*) {
        inline else => |*data, tag| handler(tag).run(ctx, data),
    };
}

// One struct per Op, in the order of kernel/protocol.zig.
const handlers = struct {
    /// Sign an EIP-1559 transaction for the encoded Call with the active wallet
    /// and settings, broadcast it, and return its hash. The nonce moves to the
    /// next value once the node accepts the transaction.
    pub const call = struct {
        pub const Data = ContractCall;
        pub const copy = copyCall;

        pub fn run(ctx: Ctx, contract: *const Data) Error!Result {
            const state = ctx.state;
            if (ctx.rpc.url.len == 0) return ctx.diag.fail("call requires an RPC URL", .{});
            const wallet = if (state.wallet) |*wallet| wallet else return ctx.diag.fail("call requires an active wallet", .{});
            const chain_id = state.chain_id orelse return ctx.diag.fail("call requires chain ID", .{});
            const nonce = state.nonce orelse return ctx.diag.fail("call requires a nonce", .{});
            const gas = state.gas orelse return ctx.diag.fail("call requires gas settings", .{});

            const transaction: tx.Transaction = .{
                .chain_id = chain_id,
                .nonce = nonce,
                .max_priority_fee = gas.max_priority_fee,
                .max_fee = gas.max_fee,
                .gas_limit = gas.limit,
                .to = contract.to,
                .data = contract.calldata,
            };
            const raw = try signTransaction(ctx, &transaction, &wallet.key);

            const raw_hex = try hex.encodeAlloc(ctx.scratch, raw);
            const response = try request(ctx, "eth_sendRawTransaction", .{@as([]const u8, raw_hex)}, "eth_sendRawTransaction RPC request failed");
            if (hex.parseFixed(32, response) == null)
                return ctx.diag.fail("eth_sendRawTransaction returned an invalid transaction hash", .{});
            // The largest nonce has no successor: ask the node again before the next call.
            state.nonce = std.math.add(u64, nonce, 1) catch null;
            return .{ .string = response };
        }
    };

    /// Return a new random wallet as { private_key, public_key, address }, each
    /// a lowercase 0x hex string (a 64-byte public key without the 0x04
    /// marker). The wallet does not become the active one.
    pub const wallet_create = struct {
        pub const no_data = "does not accept data";

        pub fn run(ctx: Ctx, _: *const void) Error!Result {
            var key = ctx.secp.generateKey(ctx.io) catch return ctx.diag.fail("Failed to create wallet", .{});
            defer key.wipe();
            const public_key = ctx.secp.publicKey(&key).?;
            return .{ .wallet = .{
                .private_key = hex.encode(32, &key.bytes),
                .public_key = hex.encode(64, &public_key),
                .address = hex.encode(20, &crypto.address(&public_key)),
            } };
        }
    };

    /// Ask the node for its chain ID, keep it for signing, and return it.
    pub const get_chain_id = struct {
        pub const no_data = "does not accept data";

        pub fn run(ctx: Ctx, _: *const void) Error!Result {
            if (ctx.rpc.url.len == 0) return ctx.diag.fail("get_chain_id requires an RPC URL", .{});

            const response = try request(ctx, "eth_chainId", .{}, "Failed to query eth_chainId");
            var bytes: [8]u8 = undefined;
            const value = hex.decode(response, &bytes) orelse &.{};
            if (value.len == 0) return ctx.diag.fail("Failed to decode eth_chainId", .{});
            const chain_id = hex.readBig(u64, value);
            if (chain_id > lua.max_integer) return ctx.diag.fail("Chain ID exceeds the Lua integer range", .{});

            ctx.state.chain_id = chain_id;
            return .{ .integer = @intCast(chain_id) };
        }
    };

    /// Make the private key the active wallet and return true. An unusable key
    /// leaves the previous wallet active.
    pub const set_wallet = struct {
        pub const Data = eth.PrivateKey;

        /// Decode the hex private key. Whether it is a valid secp256k1 key is
        /// checked when the Op runs.
        pub fn copy(co: Lua, _: Scratch, diag: *Diag) Error!Data {
            const text = co.stringAt(-1) orelse return diag.fail("set_wallet requires a private_key", .{});
            var key: eth.PrivateKey = undefined;
            const decoded = if (text.len >= 2) hex.decode(text, &key.bytes) else null;
            if (decoded != null and decoded.?.len == 32) return key;
            key.wipe();
            return diag.fail("invalid private_key or failed address derivation", .{});
        }

        pub fn run(ctx: Ctx, key: *const Data) Error!Result {
            const public_key = ctx.secp.publicKey(key) orelse
                return ctx.diag.fail("invalid private_key or failed address derivation", .{});
            if (ctx.state.wallet) |*old| old.key.wipe();
            ctx.state.wallet = .{ .key = key.*, .address = crypto.address(&public_key) };
            return .{ .boolean = true };
        }
    };

    /// Fetch the active wallet's pending nonce, keep it, and return it; return
    /// -1 without asking the node when no wallet is active.
    pub const get_nonce = struct {
        pub const no_data = "requires a runtime context and no data";

        pub fn run(ctx: Ctx, _: *const void) Error!Result {
            const wallet = ctx.state.wallet orelse return .{ .integer = -1 };
            if (ctx.rpc.url.len == 0) return ctx.diag.fail("get_nonce requires an RPC URL", .{});

            const address = hex.encode(20, &wallet.address);
            const response = try request(ctx, "eth_getTransactionCount", .{ @as([]const u8, &address), "pending" }, "Failed to query eth_getTransactionCount");
            const nonce = hex.parseQuantity(u64, response) orelse
                return ctx.diag.fail("Invalid nonce returned by eth_getTransactionCount", .{});
            if (nonce > lua.max_integer) return ctx.diag.fail("Nonce exceeds the Lua integer range", .{});

            ctx.state.nonce = nonce;
            return .{ .integer = @intCast(nonce) };
        }
    };

    /// Keep the gas settings for later calls and return true.
    pub const set_gas = struct {
        pub const Data = Gas;

        /// A Gas object's limit and 32-byte big-endian fees. Its storage is
        /// checked again here, in case Lua code changed the object.
        pub fn copy(co: Lua, _: Scratch, diag: *Diag) Error!Data {
            const top = co.getTop();
            if (!co.isTable(top) or !co.checkStack(3))
                return diag.fail("set_gas requires a runtime context and a Gas object", .{});
            defer co.setTop(top);

            _ = co.rawGetField(top, "gas_limit");
            _ = co.rawGetField(top, "max_priority_fee_per_gas");
            _ = co.rawGetField(top, "max_fee_per_gas");
            const limit = if (co.isInteger(-3)) co.toInteger(-3).? else -1;
            const priority = co.stringAt(-2) orelse "";
            const maximum = co.stringAt(-1) orelse "";
            if (limit < 0 or priority.len != 32 or maximum.len != 32)
                return diag.fail("invalid Gas object storage", .{});
            return .{
                .limit = @intCast(limit),
                .max_priority_fee = std.mem.readInt(u256, priority[0..32], .big),
                .max_fee = std.mem.readInt(u256, maximum[0..32], .big),
            };
        }

        pub fn run(ctx: Ctx, gas: *const Data) Error!Result {
            ctx.state.gas = gas.*;
            return .{ .boolean = true };
        }
    };

    /// Return the active wallet's balance at "latest" as the node's 0x
    /// quantity.
    pub const get_balance = struct {
        pub const no_data = "requires a runtime context and no data";

        pub fn run(ctx: Ctx, _: *const void) Error!Result {
            const wallet = ctx.state.wallet orelse return ctx.diag.fail("get_balance requires an active wallet", .{});
            if (ctx.rpc.url.len == 0) return ctx.diag.fail("get_balance requires an RPC URL", .{});

            const address = hex.encode(20, &wallet.address);
            const response = try request(ctx, "eth_getBalance", .{ @as([]const u8, &address), "latest" }, "eth_getBalance RPC request failed");
            if (hex.parseQuantity(eth.Wei, response) == null)
                return ctx.diag.fail("eth_getBalance returned an invalid balance quantity", .{});
            return .{ .string = response };
        }
    };

    /// Run the encoded Call against the latest state without sending a
    /// transaction and return the raw result data. The active wallet, if any,
    /// is the sender; the node picks the gas limit.
    pub const eth_call = struct {
        pub const Data = ContractCall;
        pub const copy = copyCall;

        pub fn run(ctx: Ctx, contract: *const Data) Error!Result {
            if (ctx.rpc.url.len == 0) return ctx.diag.fail("eth_call requires an RPC URL", .{});

            const CallObject = struct { to: []const u8, data: []const u8, from: ?[]const u8 = null };
            const to = hex.encode(20, &contract.to);
            const from: ?hex.Hex(20) = if (ctx.state.wallet) |wallet| hex.encode(20, &wallet.address) else null;
            const object: CallObject = .{
                .to = &to,
                .data = try hex.encodeAlloc(ctx.scratch, contract.calldata),
                .from = if (from) |*sender| sender else null,
            };
            const response = try request(ctx, "eth_call", .{ object, "latest" }, "eth_call RPC request failed");
            // Results are byte strings, so empty data is valid but odd hex lengths are not.
            if (!hex.isData(response)) return ctx.diag.fail("eth_call returned invalid result data", .{});
            return .{ .string = response };
        }
    };
};

fn handler(comptime op: Op) type {
    return @field(handlers, @tagName(op));
}

/// What the Op carries in its Request: nothing when its block has no `Data`.
fn DataOf(comptime op: Op) type {
    const h = handler(op);
    return if (@hasDecl(h, "Data")) h.Data else void;
}

/// Read Op.to and encode the compiled Call in Op.data, for both call paths.
fn copyCall(co: Lua, s: Scratch, diag: *Diag) Error!ContractCall {
    const top = co.getTop();
    defer co.setTop(top);
    const operation = top - 2;
    if (top < 3 or !co.isTable(operation) or !co.checkStack(2))
        return diag.fail("invalid call operation stack", .{});

    _ = co.rawGetField(operation, "to");
    const to = hex.parseFixed(20, co.stringAt(-1) orelse "") orelse
        return diag.fail("call requires Op.to: 0x followed by 40 hex digits", .{});
    return .{ .to = to, .calldata = try lua_abi.encodeCall(co, top, s, diag) };
}

fn signTransaction(ctx: Ctx, transaction: *const tx.Transaction, key: *const eth.PrivateKey) Error![]const u8 {
    return tx.encodeSigned(ctx.scratch, ctx.secp, transaction, key) catch |err| switch (err) {
        error.ScratchFull => error.ScratchFull,
        // The numbers are the status codes the C encoder reported.
        error.PriorityFeeAboveMax => ctx.diag.fail("cannot size signed transaction (status 1)", .{}),
        error.Overflow => ctx.diag.fail("cannot size signed transaction (status 2)", .{}),
        error.SigningFailed => ctx.diag.fail("cannot size signed transaction (status 5)", .{}),
    };
}

/// One RPC request; a failed request becomes `failure`.
fn request(ctx: Ctx, method: []const u8, params: anytype, comptime failure: []const u8) Error![]const u8 {
    return ctx.rpc.call(ctx.scratch, method, params) catch |err| switch (err) {
        error.ScratchFull => error.ScratchFull,
        error.RequestFailed => ctx.diag.fail(failure, .{}),
    };
}

test "Ctx: size" {
    // Passed by value to every operation handler.
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(56, @sizeOf(Ctx));
}

test "State: size" {
    // One per program and read by every operation, so it only grows on purpose.
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(192, @sizeOf(State));
}
