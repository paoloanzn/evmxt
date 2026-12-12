//! The EVM chain: its operations, the state they leave for each other, and
//! the services they run on, an Ethereum JSON-RPC node and secp256k1.
//!
//! The kernel runs it in a `runtime.Set` (kernel/runtime.zig), which names
//! its operations "evm.<operation>". Each operation is a tag of `Operation`,
//! its input and result types follow from the tag (`Request`, `Result`), and
//! `execute` runs it on the op thread. Only the op thread touches a Machine.

const std = @import("std");
const codec = @import("../lua/codec.zig");
const crypto = @import("../crypto/main.zig");
const datastruct = @import("../datastruct/main.zig");
const eth = @import("eth.zig");
const hex = @import("../hex.zig");
const lua_abi = @import("lua_abi.zig");
const rpc = @import("../rpc/main.zig");
const tx = @import("tx.zig");

const ErrorMessage = @import("../ErrorMessage.zig");
const Key = datastruct.Key;
const Scratch = @import("../Scratch.zig");
const Static = @import("../Static.zig");

const Machine = @This();

io: std.Io,
secp: crypto.Secp256k1,
node: rpc.HttpClient,
state: datastruct.Store(.{keys}),

pub const name = "evm";

pub const Error = ErrorMessage.Error || Scratch.Error;

/// What operations leave for later ones.
pub const keys = struct {
    pub const wallet = Key(Wallet, "evm.wallet", .{ .secret = true });
    pub const chain_id = Key(u64, "evm.chain_id", .{});
    pub const nonce = Key(u64, "evm.nonce", .{});
    pub const gas = Key(Gas, "evm.gas", .{});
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

/// global_config.evm in config.lua.
pub const Config = struct {
    /// The Ethereum JSON-RPC node; empty means none, and operations that
    /// need one fail.
    rpc_url: [:0]const u8 = "",
};

/// The most `init` takes from Static: the secp256k1 context and the RPC
/// client's URL and proxies.
pub const static_size = 128 * 1024;

pub fn init(m: *Machine, gpa: std.mem.Allocator, static: Static, io: std.Io, environ: *const std.process.Environ.Map, config: Config) Static.Error!void {
    m.* = .{ .io = io, .secp = undefined, .node = undefined, .state = .empty };
    m.node.transport.init(gpa, static, io, config.rpc_url, environ);
    errdefer m.node.deinit();
    var seed: [32]u8 = undefined;
    io.random(&seed);
    m.secp = try .init(static, &seed);
}

pub fn deinit(m: *Machine) void {
    m.state.deinit();
    m.secp.deinit();
    m.node.deinit();
}

/// Values are the operations' order; `runtime.Set` numbers them for Lua.
pub const Operation = enum(u8) {
    call = 0,
    wallet_create = 1,
    get_chain_id = 2,
    set_wallet = 3,
    get_nonce = 4,
    set_gas = 5,
    get_balance = 6,
    eth_call = 7,
};

/// What the operation takes from Lua (see kernel/lua/codec.zig).
pub fn Request(comptime op: Operation) type {
    return switch (op) {
        .call, .eth_call => lua_abi.Call,
        .set_wallet => KeyInput,
        .set_gas => GasInput,
        .wallet_create, .get_chain_id, .get_nonce, .get_balance => void,
    };
}

/// What the operation hands back to Lua. Slices point into its scratch.
pub fn Result(comptime op: Operation) type {
    return switch (op) {
        .call, .get_balance, .eth_call => []const u8,
        .wallet_create => NewWallet,
        .get_chain_id, .get_nonce => i64,
        .set_wallet, .set_gas => bool,
    };
}

/// Run the operation. On failure, `message` says why.
pub fn execute(m: *Machine, comptime op: Operation, request: *const Request(op), s: Scratch, message: *ErrorMessage) Error!Result(op) {
    switch (op) {
        .call => return m.call(s, message, request),
        .wallet_create => return m.walletCreate(message),
        .get_chain_id => return m.getChainId(s, message),
        .set_wallet => return m.setWallet(message, request),
        .get_nonce => return m.getNonce(s, message),
        .set_gas => return m.setGas(request),
        .get_balance => return m.getBalance(s, message),
        .eth_call => return m.ethCall(s, message, request),
    }
}

const invalid_key = "invalid private_key or failed address derivation";

/// set_wallet's input: a private key as hex text. Whether it is a valid
/// secp256k1 key is checked when the operation runs.
pub const KeyInput = struct {
    key: eth.PrivateKey,

    pub const expected = "a private_key";
    pub const invalid = invalid_key;

    pub fn parse(text: []const u8) ?KeyInput {
        var key: eth.PrivateKey = undefined;
        const decoded = if (text.len >= 2) hex.decode(text, &key.bytes) else null;
        if (decoded != null and decoded.?.len == 32) return .{ .key = key };
        key.wipe();
        return null;
    }
};

/// set_gas's input: a Gas object (lua-lib/evm/gas.lua), with its fees as 32-byte
/// big-endian strings.
pub const GasInput = struct {
    gas_limit: u64,
    max_priority_fee_per_gas: [32]u8,
    max_fee_per_gas: [32]u8,

    pub const lua_class: codec.Class = .{ .module = "lua-lib.evm.gas", .name = "Gas" };
    pub const expected = "a runtime context and a Gas object";
    pub const invalid = "invalid Gas object storage";
};

/// wallet_create's result, as lowercase 0x hex strings.
pub const NewWallet = struct {
    private_key: hex.Hex(32),
    public_key: hex.Hex(64),
    address: hex.Hex(20),
};

/// Sign an EIP-1559 transaction for the encoded call with the active wallet
/// and settings, broadcast it, and return its hash. The nonce moves to the
/// next value once the node accepts the transaction.
fn call(m: *Machine, s: Scratch, message: *ErrorMessage, contract: *const lua_abi.Call) Error![]const u8 {
    if (!m.node.configured()) return message.fail("evm.call requires an RPC URL", .{});
    const wallet = m.state.ptr(keys.wallet) orelse return message.fail("evm.call requires an active wallet", .{});
    const chain_id = m.state.get(keys.chain_id) orelse return message.fail("evm.call requires chain ID", .{});
    const nonce = m.state.get(keys.nonce) orelse return message.fail("evm.call requires a nonce", .{});
    const gas = m.state.get(keys.gas) orelse return message.fail("evm.call requires gas settings", .{});

    const transaction: tx.Transaction = .{
        .chain_id = chain_id,
        .nonce = nonce,
        .max_priority_fee = gas.max_priority_fee,
        .max_fee = gas.max_fee,
        .gas_limit = gas.limit,
        .to = contract.to,
        .data = contract.calldata,
    };
    const raw = tx.encodeSigned(s, m.secp, &transaction, &wallet.key) catch |err| switch (err) {
        error.ScratchFull => return error.ScratchFull,
        // The numbers are the status codes the C encoder reported.
        error.PriorityFeeAboveMax => return message.fail("cannot size signed transaction (status 1)", .{}),
        error.Overflow => return message.fail("cannot size signed transaction (status 2)", .{}),
        error.SigningFailed => return message.fail("cannot size signed transaction (status 5)", .{}),
    };

    const raw_hex = try hex.encodeAlloc(s, raw);
    const response = try m.query(s, message, "eth_sendRawTransaction", .{@as([]const u8, raw_hex)}, "eth_sendRawTransaction RPC request failed");
    if (hex.parseFixed(32, response) == null)
        return message.fail("eth_sendRawTransaction returned an invalid transaction hash", .{});
    // The largest nonce has no successor: ask the node again before the next call.
    if (std.math.add(u64, nonce, 1)) |next| m.state.put(keys.nonce, next) else |_| m.state.remove(keys.nonce);
    return response;
}

/// Return a new random wallet. A 64-byte public key, without the 0x04
/// marker. The wallet does not become the active one.
fn walletCreate(m: *Machine, message: *ErrorMessage) Error!NewWallet {
    var key = m.secp.generateKey(m.io) catch return message.fail("Failed to create wallet", .{});
    defer key.wipe();
    const public_key = m.secp.publicKey(&key).?;
    return .{
        .private_key = hex.encode(32, &key.bytes),
        .public_key = hex.encode(64, &public_key),
        .address = hex.encode(20, &eth.address(&public_key)),
    };
}

/// Ask the node for its chain ID, keep it for signing, and return it.
fn getChainId(m: *Machine, s: Scratch, message: *ErrorMessage) Error!i64 {
    if (!m.node.configured()) return message.fail("evm.get_chain_id requires an RPC URL", .{});

    const response = try m.query(s, message, "eth_chainId", .{}, "Failed to query eth_chainId");
    var bytes: [8]u8 = undefined;
    const value = hex.decode(response, &bytes) orelse &.{};
    if (value.len == 0) return message.fail("Failed to decode eth_chainId", .{});
    const chain_id = hex.readBig(u64, value);
    const result = std.math.cast(i64, chain_id) orelse return message.fail("Chain ID exceeds the Lua integer range", .{});

    m.state.put(keys.chain_id, chain_id);
    return result;
}

/// Make the private key the active wallet and return true. An unusable key
/// leaves the previous wallet active.
fn setWallet(m: *Machine, message: *ErrorMessage, input: *const KeyInput) Error!bool {
    const public_key = m.secp.publicKey(&input.key) orelse return message.fail(invalid_key, .{});
    m.state.put(keys.wallet, .{ .key = input.key, .address = eth.address(&public_key) });
    return true;
}

/// Fetch the active wallet's pending nonce, keep it, and return it; return
/// -1 without asking the node when no wallet is active.
fn getNonce(m: *Machine, s: Scratch, message: *ErrorMessage) Error!i64 {
    const wallet = m.state.ptr(keys.wallet) orelse return -1;
    if (!m.node.configured()) return message.fail("evm.get_nonce requires an RPC URL", .{});

    const address = hex.encode(20, &wallet.address);
    const response = try m.query(s, message, "eth_getTransactionCount", .{ @as([]const u8, &address), "pending" }, "Failed to query eth_getTransactionCount");
    const nonce = hex.parseQuantity(u64, response) orelse
        return message.fail("Invalid nonce returned by eth_getTransactionCount", .{});
    const result = std.math.cast(i64, nonce) orelse return message.fail("Nonce exceeds the Lua integer range", .{});

    m.state.put(keys.nonce, nonce);
    return result;
}

/// Keep the gas settings for later calls and return true.
fn setGas(m: *Machine, input: *const GasInput) bool {
    m.state.put(keys.gas, .{
        .limit = input.gas_limit,
        .max_priority_fee = std.mem.readInt(u256, &input.max_priority_fee_per_gas, .big),
        .max_fee = std.mem.readInt(u256, &input.max_fee_per_gas, .big),
    });
    return true;
}

/// Return the active wallet's balance at "latest" as the node's 0x quantity.
fn getBalance(m: *Machine, s: Scratch, message: *ErrorMessage) Error![]const u8 {
    const wallet = m.state.ptr(keys.wallet) orelse return message.fail("evm.get_balance requires an active wallet", .{});
    if (!m.node.configured()) return message.fail("evm.get_balance requires an RPC URL", .{});

    const address = hex.encode(20, &wallet.address);
    const response = try m.query(s, message, "eth_getBalance", .{ @as([]const u8, &address), "latest" }, "eth_getBalance RPC request failed");
    if (hex.parseQuantity(eth.Wei, response) == null)
        return message.fail("eth_getBalance returned an invalid balance quantity", .{});
    return response;
}

/// Run the encoded call against the latest state without sending a
/// transaction and return the raw result data. The active wallet, if any,
/// is the sender; the node picks the gas limit.
fn ethCall(m: *Machine, s: Scratch, message: *ErrorMessage, contract: *const lua_abi.Call) Error![]const u8 {
    if (!m.node.configured()) return message.fail("evm.eth_call requires an RPC URL", .{});

    const CallObject = struct { to: []const u8, data: []const u8, from: ?[]const u8 = null };
    const to = hex.encode(20, &contract.to);
    const from: ?hex.Hex(20) = if (m.state.ptr(keys.wallet)) |wallet| hex.encode(20, &wallet.address) else null;
    const object: CallObject = .{
        .to = &to,
        .data = try hex.encodeAlloc(s, contract.calldata),
        .from = if (from) |*sender| sender else null,
    };
    const response = try m.query(s, message, "eth_call", .{ object, "latest" }, "eth_call RPC request failed");
    // Results are byte strings, so empty data is valid but odd hex lengths are not.
    if (!hex.isData(response)) return message.fail("eth_call returned invalid result data", .{});
    return response;
}

/// One RPC request; a failed request becomes `failure`.
fn query(m: *Machine, s: Scratch, message: *ErrorMessage, method: []const u8, params: anytype, comptime failure: []const u8) Error![]const u8 {
    return m.node.call(s, []const u8, method, params) catch |err| switch (err) {
        error.ScratchFull => error.ScratchFull,
        error.RequestFailed => message.fail(failure, .{}),
    };
}

test "Machine: every input and result converts to and from Lua" {
    inline for (comptime std.meta.tags(Operation)) |op| {
        _ = codec.shape(Request(op));
        _ = &struct {
            fn push(co: @import("../lua/main.zig").Lua, result: *const Result(op)) void {
                codec.push(co, Result(op), result);
            }
        }.push;
    }
}

test "KeyInput: parse" {
    var text: [66]u8 = undefined;
    text[0..2].* = "0x".*;
    @memset(text[2..], '1');
    try std.testing.expectEqual(@as([32]u8, @splat(0x11)), KeyInput.parse(&text).?.key.bytes);
    try std.testing.expectEqual(null, KeyInput.parse("0x1234"));
    @memset(text[2..], 'z');
    try std.testing.expectEqual(null, KeyInput.parse(&text));
}
