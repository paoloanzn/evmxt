//! The operations program.lua can yield (lua-lib/ops.lua).
//!
//! A handler finds its operation on the coroutine stack as
//! [operation, index, data]. On success it pushes exactly one response. On
//! failure it leaves the stack as it found it and describes the failure in
//! the Diag, which the runtime prints.
//!
//! Handlers use the stack and Scratch only: Ctx has no Heap on purpose.

const std = @import("std");
const c = @import("c");
const eth = @import("eth.zig");
const hex = @import("hex.zig");
const lua = @import("lua.zig");
const mem = @import("mem.zig");
const rpc = @import("rpc.zig");

const Lua = lua.Lua;
const Scratch = mem.Scratch;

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

/// Everything an operation can touch.
pub const Ctx = struct {
    co: Lua,
    state: *State,
    rpc: *rpc.Client,
    scratch: Scratch,
    diag: *Diag,
};

pub const Error = Diag.Failure || Scratch.Error;

pub fn run(op: Op, ctx: Ctx) Error!void {
    return switch (op) {
        .call => call(ctx),
        .wallet_create => walletCreate(ctx),
        .get_chain_id => getChainId(ctx),
        .set_wallet => setWallet(ctx),
        .get_nonce => getNonce(ctx),
        .set_gas => setGas(ctx),
        .get_balance => getBalance(ctx),
        .eth_call => ethCall(ctx),
    };
}

/// Encode the compiled Call in Op.data, sign an EIP-1559 transaction with the
/// active wallet and settings, broadcast it, and return its hash. The nonce
/// moves to the next value once the node accepts the transaction.
fn call(ctx: Ctx) Error!void {
    const state = ctx.state;
    if (ctx.rpc.url.len == 0) return ctx.diag.fail("call requires an RPC URL", .{});
    const wallet = if (state.wallet) |*wallet| wallet else return ctx.diag.fail("call requires an active wallet", .{});
    const chain_id = state.chain_id orelse return ctx.diag.fail("call requires chain ID", .{});
    const nonce = state.nonce orelse return ctx.diag.fail("call requires a nonce", .{});
    const gas = state.gas orelse return ctx.diag.fail("call requires gas settings", .{});
    const contract = try prepareContractCall(ctx);

    var tx = std.mem.zeroes(c.eip_1559_tx);
    tx.chain_id = chain_id;
    tx.nonce = nonce;
    std.mem.writeInt(u256, &tx.max_priority_fee_per_gas, gas.max_priority_fee, .big);
    std.mem.writeInt(u256, &tx.max_fee_per_gas, gas.max_fee, .big);
    tx.gas_limit = gas.limit;
    tx.to = &contract.to;
    tx.data = contract.calldata.ptr;
    tx.data_len = contract.calldata.len;
    const raw = try signTransaction(ctx, &tx, &wallet.key);

    const raw_hex = try hex.encodeAlloc(ctx.scratch, raw);
    const response = try request(ctx, "eth_sendRawTransaction", .{@as([]const u8, raw_hex)}, "eth_sendRawTransaction RPC request failed");
    if (hex.parseFixed(32, response) == null)
        return ctx.diag.fail("eth_sendRawTransaction returned an invalid transaction hash", .{});
    // The largest nonce has no successor: ask the node again before the next call.
    state.nonce = std.math.add(u64, nonce, 1) catch null;
    ctx.co.pushString(response);
}

/// Run the compiled Call against the latest state without sending a
/// transaction and return the raw result data. The active wallet, if any, is
/// the sender; the node picks the gas limit.
fn ethCall(ctx: Ctx) Error!void {
    if (ctx.rpc.url.len == 0) return ctx.diag.fail("eth_call requires an RPC URL", .{});
    const contract = try prepareContractCall(ctx);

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
    ctx.co.pushString(response);
}

/// Return a new random wallet as { private_key, public_key, address }, each a
/// lowercase 0x hex string (a 64-byte public key without the 0x04 marker).
/// The wallet does not become the active one.
fn walletCreate(ctx: Ctx) Error!void {
    const co = ctx.co;
    if (!co.isNil(-1)) return ctx.diag.fail("wallet_create does not accept data", .{});

    var key: eth.PrivateKey = undefined;
    defer key.wipe();
    var public_key: [64]u8 = undefined;
    var address: eth.Address = undefined;
    if (c.generate_eth_wallet(&key.bytes, &public_key, &address) != 0)
        return ctx.diag.fail("Failed to create wallet", .{});

    var key_hex = hex.encode(32, &key.bytes);
    defer std.crypto.secureZero(u8, &key_hex);
    co.createTable(0, 3);
    co.pushString(&key_hex);
    co.setField(-2, "private_key");
    co.pushString(&hex.encode(64, &public_key));
    co.setField(-2, "public_key");
    co.pushString(&hex.encode(20, &address));
    co.setField(-2, "address");
}

/// Ask the node for its chain ID, keep it for signing, and return it.
fn getChainId(ctx: Ctx) Error!void {
    if (!ctx.co.isNil(-1)) return ctx.diag.fail("get_chain_id does not accept data", .{});
    if (ctx.rpc.url.len == 0) return ctx.diag.fail("get_chain_id requires an RPC URL", .{});

    const response = try request(ctx, "eth_chainId", .{}, "Failed to query eth_chainId");
    var bytes: [8]u8 = undefined;
    const value = hex.decode(response, &bytes) orelse &.{};
    if (value.len == 0) return ctx.diag.fail("Failed to decode eth_chainId", .{});
    const chain_id = hex.readBig(u64, value);
    if (chain_id > lua.max_integer) return ctx.diag.fail("Chain ID exceeds the Lua integer range", .{});

    ctx.co.pushInteger(@intCast(chain_id));
    ctx.state.chain_id = chain_id;
}

/// Make the given hex private key the active wallet and return true. An
/// unusable key leaves the previous wallet active.
fn setWallet(ctx: Ctx) Error!void {
    const text = ctx.co.stringAt(-1) orelse return ctx.diag.fail("set_wallet requires a private_key", .{});

    var key: eth.PrivateKey = undefined;
    defer key.wipe();
    var address: eth.Address = undefined;
    const decoded = if (text.len >= 2) hex.decode(text, &key.bytes) else null;
    if (decoded == null or decoded.?.len != 32 or c.derive_address(&key.bytes, &address) != 0)
        return ctx.diag.fail("invalid private_key or failed address derivation", .{});

    if (ctx.state.wallet) |*old| old.key.wipe();
    ctx.state.wallet = .{ .key = key, .address = address };
    ctx.co.pushBoolean(true);
}

/// Fetch the active wallet's pending nonce, keep it, and return it; return -1
/// without asking the node when no wallet is active.
fn getNonce(ctx: Ctx) Error!void {
    if (!ctx.co.isNil(-1)) return ctx.diag.fail("get_nonce requires a runtime context and no data", .{});
    const wallet = ctx.state.wallet orelse return ctx.co.pushInteger(-1);
    if (ctx.rpc.url.len == 0) return ctx.diag.fail("get_nonce requires an RPC URL", .{});

    const address = hex.encode(20, &wallet.address);
    const response = try request(ctx, "eth_getTransactionCount", .{ @as([]const u8, &address), "pending" }, "Failed to query eth_getTransactionCount");
    const nonce = hex.parseQuantity(u64, response) orelse
        return ctx.diag.fail("Invalid nonce returned by eth_getTransactionCount", .{});
    if (nonce > lua.max_integer) return ctx.diag.fail("Nonce exceeds the Lua integer range", .{});

    ctx.state.nonce = nonce;
    ctx.co.pushInteger(@intCast(nonce));
}

/// Return the active wallet's balance at "latest" as the node's 0x quantity.
fn getBalance(ctx: Ctx) Error!void {
    if (!ctx.co.isNil(-1)) return ctx.diag.fail("get_balance requires a runtime context and no data", .{});
    const wallet = ctx.state.wallet orelse return ctx.diag.fail("get_balance requires an active wallet", .{});
    if (ctx.rpc.url.len == 0) return ctx.diag.fail("get_balance requires an RPC URL", .{});

    const address = hex.encode(20, &wallet.address);
    const response = try request(ctx, "eth_getBalance", .{ @as([]const u8, &address), "latest" }, "eth_getBalance RPC request failed");
    if (hex.parseQuantity(eth.Wei, response) == null)
        return ctx.diag.fail("eth_getBalance returned an invalid balance quantity", .{});
    ctx.co.pushString(response);
}

/// Copy a Gas object's limit and 32-byte big-endian fees and return true. Its
/// storage is checked again here, in case Lua code changed the object.
fn setGas(ctx: Ctx) Error!void {
    const co = ctx.co;
    const top = co.getTop();
    if (!co.isTable(top) or !co.checkStack(3))
        return ctx.diag.fail("set_gas requires a runtime context and a Gas object", .{});
    errdefer co.setTop(top);

    _ = co.rawGetField(top, "gas_limit");
    _ = co.rawGetField(top, "max_priority_fee_per_gas");
    _ = co.rawGetField(top, "max_fee_per_gas");
    const limit = if (co.isInteger(-3)) co.toInteger(-3).? else -1;
    const priority = co.stringAt(-2) orelse "";
    const maximum = co.stringAt(-1) orelse "";
    if (limit < 0 or priority.len != 32 or maximum.len != 32)
        return ctx.diag.fail("invalid Gas object storage", .{});

    ctx.state.gas = .{
        .limit = @intCast(limit),
        .max_priority_fee = std.mem.readInt(u256, priority[0..32], .big),
        .max_fee = std.mem.readInt(u256, maximum[0..32], .big),
    };
    co.setTop(top);
    co.pushBoolean(true);
}

const ContractCall = struct {
    to: eth.Address,
    calldata: []const u8,
};

/// Read Op.to and encode the compiled Call in Op.data, for both call paths.
fn prepareContractCall(ctx: Ctx) Error!ContractCall {
    const co = ctx.co;
    const top = co.getTop();
    if (top < 3) return ctx.diag.fail("invalid call operation stack", .{});
    defer co.setTop(top);

    const operation = top - 2;
    if (!co.isTable(operation) or !co.checkStack(2)) return ctx.diag.fail("invalid call operation stack", .{});
    _ = co.rawGetField(operation, "to");
    const to = hex.parseFixed(20, co.stringAt(-1) orelse "") orelse
        return ctx.diag.fail("call requires Op.to: 0x followed by 40 hex digits", .{});
    return .{ .to = to, .calldata = try encodeCall(ctx, top) };
}

fn encodeCall(ctx: Ctx, call_index: c_int) Error![]const u8 {
    var buffer: c.abi_buffer = .{ .data = null, .len = 0 };
    var message: [2048:0]u8 = @splat(0);
    if (c.lua_abi_encode_call(ctx.co.L, call_index, &buffer, &message, message.len) == 0)
        return ctx.diag.fail("{s}", .{std.mem.sliceTo(&message, 0)});
    defer c.abi_buffer_free(&buffer);
    if (buffer.len == 0) return &.{};
    return ctx.scratch.dupe(u8, buffer.data[0..buffer.len]);
}

fn signTransaction(ctx: Ctx, tx: *const c.eip_1559_tx, key: *const eth.PrivateKey) Error![]const u8 {
    var size: usize = 0;
    var status = c.eip_1559_tx_encode(tx, &key.bytes, null, 0, &size);
    if (status != c.EIP_1559_NO_SPACE)
        return ctx.diag.fail("cannot size signed transaction (status {d})", .{status});
    const raw = try ctx.scratch.alloc(u8, size);
    status = c.eip_1559_tx_encode(tx, &key.bytes, raw.ptr, raw.len, &size);
    if (status != c.EIP_1559_OK)
        return ctx.diag.fail("cannot encode signed transaction (status {d})", .{status});
    return raw[0..size];
}

/// One RPC request; a failed request becomes `failure`.
fn request(ctx: Ctx, method: [:0]const u8, params: anytype, comptime failure: []const u8) Error![]const u8 {
    return ctx.rpc.call(ctx.scratch, method, params) catch |err| switch (err) {
        error.ScratchFull => error.ScratchFull,
        error.RequestFailed => ctx.diag.fail(failure, .{}),
    };
}
