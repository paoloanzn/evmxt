//! The operations program.lua can yield (kernel/protocol.zig), in three steps:
//!
//! - `copy`, on the main thread, reads an Op from the coroutine stack as
//!   [operation, index, data] into a `Request` and leaves the stack as it
//!   found it. The Request's bytes live in the scratch it is given.
//! - `run`, on the op thread, performs a Request against the kernel state.
//!   It returns a `Result`, or describes the failure in the Diag.
//! - `push`, on the main thread, hands a Result to Lua.
//!
//! A problem in an Op's data is kept in its Request and reported by `run`,
//! so Ops fail in the same order and with the same messages as when the
//! handlers read Lua directly.
//!
//! Handlers use Scratch only: Ctx has no Heap and no Lua on purpose.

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

/// Everything an operation can touch. Only the op thread holds one.
pub const Ctx = struct {
    io: std.Io,
    secp: crypto.Secp256k1,
    state: *State,
    rpc: *rpc.Client,
    scratch: Scratch,
    diag: *Diag,
};

pub const Error = Diag.Failure || Scratch.Error;

/// An Op copied out of Lua. Slices point into the scratch given to `copy`.
pub const Request = union(Op) {
    call: Contract,
    wallet_create: Data,
    get_chain_id: Data,
    set_wallet: KeyText,
    get_nonce: Data,
    set_gas: GasData,
    get_balance: Data,
    eth_call: Contract,

    /// Wipe the private key a set_wallet Request holds.
    pub fn wipe(r: *Request) void {
        switch (r.*) {
            .set_wallet => |*key| std.crypto.secureZero(u8, &key.bytes),
            else => {},
        }
    }

    /// Whether the Op's call did not fit in the request's scratch.
    pub fn tooLarge(r: *const Request) bool {
        return switch (r.*) {
            .call, .eth_call => |contract| contract == .too_large,
            else => false,
        };
    }
};

/// Op.data of an operation that takes none.
pub const Data = enum { nil, present };

/// Op.data of set_wallet. A usable key is 66 characters at most, so longer
/// text is only marked as too long.
pub const KeyText = struct {
    bytes: [66]u8 = undefined,
    len: u8 = 0,
    kind: enum { missing, text, too_long } = .missing,
};

/// Op.data of set_gas: the copied settings, or why there are none.
pub const GasData = union(enum) {
    not_gas,
    invalid,
    gas: Gas,
};

/// Op.to and the encoded Call, or the first problem found reading them.
pub const Contract = union(enum) {
    call: ContractCall,
    invalid_stack,
    invalid_to,
    /// The encoder's message.
    invalid_call: []const u8,
    /// Encoding did not fit in the request's scratch.
    too_large: usize,
};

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

// Main thread: copying Ops out of Lua.

/// Read the Op on the stack as [operation, index, data] into a Request whose
/// bytes live in `s`, leaving the stack as it was.
pub fn copy(op: Op, co: Lua, s: Scratch, diag: *Diag) Request {
    return switch (op) {
        .call => .{ .call = copyContract(co, s, diag) },
        .eth_call => .{ .eth_call = copyContract(co, s, diag) },
        .wallet_create => .{ .wallet_create = copyData(co) },
        .get_chain_id => .{ .get_chain_id = copyData(co) },
        .get_nonce => .{ .get_nonce = copyData(co) },
        .get_balance => .{ .get_balance = copyData(co) },
        .set_wallet => .{ .set_wallet = copyKey(co) },
        .set_gas => .{ .set_gas = copyGas(co) },
    };
}

fn copyData(co: Lua) Data {
    return if (co.isNil(-1)) .nil else .present;
}

fn copyKey(co: Lua) KeyText {
    const text = co.stringAt(-1) orelse return .{};
    var key: KeyText = .{ .kind = .too_long };
    if (text.len > key.bytes.len) return key;
    @memcpy(key.bytes[0..text.len], text);
    key.len = @intCast(text.len);
    key.kind = .text;
    return key;
}

/// A Gas object's limit and 32-byte big-endian fees. Its storage is checked
/// again here, in case Lua code changed the object.
fn copyGas(co: Lua) GasData {
    const top = co.getTop();
    if (!co.isTable(top) or !co.checkStack(3)) return .not_gas;
    defer co.setTop(top);

    _ = co.rawGetField(top, "gas_limit");
    _ = co.rawGetField(top, "max_priority_fee_per_gas");
    _ = co.rawGetField(top, "max_fee_per_gas");
    const limit = if (co.isInteger(-3)) co.toInteger(-3).? else -1;
    const priority = co.stringAt(-2) orelse "";
    const maximum = co.stringAt(-1) orelse "";
    if (limit < 0 or priority.len != 32 or maximum.len != 32) return .invalid;
    return .{ .gas = .{
        .limit = @intCast(limit),
        .max_priority_fee = std.mem.readInt(u256, priority[0..32], .big),
        .max_fee = std.mem.readInt(u256, maximum[0..32], .big),
    } };
}

/// Read Op.to and encode the compiled Call in Op.data, for both call paths.
fn copyContract(co: Lua, s: Scratch, diag: *Diag) Contract {
    const top = co.getTop();
    if (top < 3) return .invalid_stack;
    defer co.setTop(top);

    const operation = top - 2;
    if (!co.isTable(operation) or !co.checkStack(2)) return .invalid_stack;
    _ = co.rawGetField(operation, "to");
    const to = hex.parseFixed(20, co.stringAt(-1) orelse "") orelse return .invalid_to;
    const calldata = lua_abi.encodeCall(co, top, s, diag) catch |err| return switch (err) {
        error.ScratchFull => .{ .too_large = s.fba.buffer.len },
        error.OperationFailed => .{ .invalid_call = copyBytes(s, diag.message) catch
            return .{ .too_large = s.fba.buffer.len } },
    };
    return .{ .call = .{ .to = to, .calldata = calldata } };
}

fn copyBytes(s: Scratch, bytes: []const u8) Scratch.Error![]const u8 {
    const out = try s.alloc(u8, bytes.len);
    @memcpy(out, bytes);
    return out;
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

// Op thread: running Requests.

pub fn run(r: *const Request, ctx: Ctx) Error!Result {
    return switch (r.*) {
        .call => |*contract| call(ctx, contract),
        .wallet_create => |data| walletCreate(ctx, data),
        .get_chain_id => |data| getChainId(ctx, data),
        .set_wallet => |*key| setWallet(ctx, key),
        .get_nonce => |data| getNonce(ctx, data),
        .set_gas => |gas| setGas(ctx, gas),
        .get_balance => |data| getBalance(ctx, data),
        .eth_call => |*contract| ethCall(ctx, contract),
    };
}

/// Sign an EIP-1559 transaction for the encoded Call with the active wallet
/// and settings, broadcast it, and return its hash. The nonce moves to the
/// next value once the node accepts the transaction.
fn call(ctx: Ctx, contract: *const Contract) Error!Result {
    const state = ctx.state;
    if (ctx.rpc.url.len == 0) return ctx.diag.fail("call requires an RPC URL", .{});
    const wallet = if (state.wallet) |*wallet| wallet else return ctx.diag.fail("call requires an active wallet", .{});
    const chain_id = state.chain_id orelse return ctx.diag.fail("call requires chain ID", .{});
    const nonce = state.nonce orelse return ctx.diag.fail("call requires a nonce", .{});
    const gas = state.gas orelse return ctx.diag.fail("call requires gas settings", .{});
    const encoded = try contractCall(ctx, .call, contract);

    const transaction: tx.Transaction = .{
        .chain_id = chain_id,
        .nonce = nonce,
        .max_priority_fee = gas.max_priority_fee,
        .max_fee = gas.max_fee,
        .gas_limit = gas.limit,
        .to = encoded.to,
        .data = encoded.calldata,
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

/// Run the encoded Call against the latest state without sending a
/// transaction and return the raw result data. The active wallet, if any, is
/// the sender; the node picks the gas limit.
fn ethCall(ctx: Ctx, contract: *const Contract) Error!Result {
    if (ctx.rpc.url.len == 0) return ctx.diag.fail("eth_call requires an RPC URL", .{});
    const encoded = try contractCall(ctx, .eth_call, contract);

    const CallObject = struct { to: []const u8, data: []const u8, from: ?[]const u8 = null };
    const to = hex.encode(20, &encoded.to);
    const from: ?hex.Hex(20) = if (ctx.state.wallet) |wallet| hex.encode(20, &wallet.address) else null;
    const object: CallObject = .{
        .to = &to,
        .data = try hex.encodeAlloc(ctx.scratch, encoded.calldata),
        .from = if (from) |*sender| sender else null,
    };
    const response = try request(ctx, "eth_call", .{ object, "latest" }, "eth_call RPC request failed");
    // Results are byte strings, so empty data is valid but odd hex lengths are not.
    if (!hex.isData(response)) return ctx.diag.fail("eth_call returned invalid result data", .{});
    return .{ .string = response };
}

/// The encoded Call, or the problem `copy` found while reading it.
fn contractCall(ctx: Ctx, op: Op, contract: *const Contract) Error!ContractCall {
    return switch (contract.*) {
        .call => |encoded| encoded,
        .invalid_stack => ctx.diag.fail("invalid call operation stack", .{}),
        .invalid_to => ctx.diag.fail("call requires Op.to: 0x followed by 40 hex digits", .{}),
        .invalid_call => |message| ctx.diag.fail("{s}", .{message}),
        .too_large => |size| ctx.diag.fail("{t} needs more than {d} KiB of request memory", .{ op, size >> 10 }),
    };
}

/// Return a new random wallet as { private_key, public_key, address }, each a
/// lowercase 0x hex string (a 64-byte public key without the 0x04 marker).
/// The wallet does not become the active one.
fn walletCreate(ctx: Ctx, data: Data) Error!Result {
    if (data != .nil) return ctx.diag.fail("wallet_create does not accept data", .{});

    var key = ctx.secp.generateKey(ctx.io) catch return ctx.diag.fail("Failed to create wallet", .{});
    defer key.wipe();
    const public_key = ctx.secp.publicKey(&key).?;
    return .{ .wallet = .{
        .private_key = hex.encode(32, &key.bytes),
        .public_key = hex.encode(64, &public_key),
        .address = hex.encode(20, &crypto.address(&public_key)),
    } };
}

/// Ask the node for its chain ID, keep it for signing, and return it.
fn getChainId(ctx: Ctx, data: Data) Error!Result {
    if (data != .nil) return ctx.diag.fail("get_chain_id does not accept data", .{});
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

/// Make the given hex private key the active wallet and return true. An
/// unusable key leaves the previous wallet active.
fn setWallet(ctx: Ctx, text: *const KeyText) Error!Result {
    if (text.kind == .missing) return ctx.diag.fail("set_wallet requires a private_key", .{});

    var key: eth.PrivateKey = undefined;
    defer key.wipe();
    const decoded = if (text.kind == .text and text.len >= 2) hex.decode(text.bytes[0..text.len], &key.bytes) else null;
    const public_key = (if (decoded != null and decoded.?.len == 32) ctx.secp.publicKey(&key) else null) orelse
        return ctx.diag.fail("invalid private_key or failed address derivation", .{});

    if (ctx.state.wallet) |*old| old.key.wipe();
    ctx.state.wallet = .{ .key = key, .address = crypto.address(&public_key) };
    return .{ .boolean = true };
}

/// Fetch the active wallet's pending nonce, keep it, and return it; return -1
/// without asking the node when no wallet is active.
fn getNonce(ctx: Ctx, data: Data) Error!Result {
    if (data != .nil) return ctx.diag.fail("get_nonce requires a runtime context and no data", .{});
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

/// Return the active wallet's balance at "latest" as the node's 0x quantity.
fn getBalance(ctx: Ctx, data: Data) Error!Result {
    if (data != .nil) return ctx.diag.fail("get_balance requires a runtime context and no data", .{});
    const wallet = ctx.state.wallet orelse return ctx.diag.fail("get_balance requires an active wallet", .{});
    if (ctx.rpc.url.len == 0) return ctx.diag.fail("get_balance requires an RPC URL", .{});

    const address = hex.encode(20, &wallet.address);
    const response = try request(ctx, "eth_getBalance", .{ @as([]const u8, &address), "latest" }, "eth_getBalance RPC request failed");
    if (hex.parseQuantity(eth.Wei, response) == null)
        return ctx.diag.fail("eth_getBalance returned an invalid balance quantity", .{});
    return .{ .string = response };
}

/// Keep the copied gas settings and return true.
fn setGas(ctx: Ctx, data: GasData) Error!Result {
    switch (data) {
        .not_gas => return ctx.diag.fail("set_gas requires a runtime context and a Gas object", .{}),
        .invalid => return ctx.diag.fail("invalid Gas object storage", .{}),
        .gas => |gas| ctx.state.gas = gas,
    }
    return .{ .boolean = true };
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
