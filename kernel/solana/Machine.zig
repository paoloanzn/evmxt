//! The Solana chain: its operations, the state they leave for each other,
//! and the Solana JSON-RPC node they reach. Keys are Ed25519; keys,
//! signatures and blockhashes cross the Lua boundary as base58 text.
//!
//! The kernel runs it in a `runtime.Set` (kernel/runtime.zig), which names
//! its operations "solana.<operation>". Only the op thread touches a Machine.

const std = @import("std");
const base58 = @import("base58.zig");
const codec = @import("../lua/codec.zig");
const datastruct = @import("../datastruct/main.zig");
const lua = @import("../lua/main.zig");
const lua_borsh = @import("lua_borsh.zig");
const rpc = @import("../rpc/main.zig");
const tx = @import("tx.zig");

const Ed25519 = tx.Ed25519;
const Error = @import("../Error.zig");
const Key = datastruct.Key;
const Lua = lua.Lua;
const Scratch = @import("../Scratch.zig");
const Static = @import("../Static.zig");

const Machine = @This();

io: std.Io,
node: rpc.HttpClient,
state: datastruct.Store(.{keys}),

pub const name = "solana";

pub const Failure = Error.Failure || Scratch.Error;

/// What operations leave for later ones.
pub const keys = struct {
    pub const wallet = Key(Ed25519.KeyPair, "solana.wallet", .{ .secret = true });
};

/// global_config.solana in config.lua.
pub const Config = struct {
    /// The Solana JSON-RPC node; empty means none, and operations that need
    /// one fail.
    rpc_url: [:0]const u8 = "",
};

/// The most `init` takes from Static: the RPC client's URL and proxies.
pub const static_size = 64 * 1024;

pub fn init(m: *Machine, gpa: std.mem.Allocator, static: Static, io: std.Io, environ: *const std.process.Environ.Map, config: Config) Static.Error!void {
    m.* = .{ .io = io, .node = undefined, .state = .empty };
    m.node.transport.init(gpa, static, io, config.rpc_url, environ);
}

pub fn deinit(m: *Machine) void {
    m.state.deinit();
    m.node.deinit();
}

/// Values are the operations' order; `runtime.Set` numbers them for Lua.
pub const Operation = enum(u8) {
    wallet_create = 0,
    set_wallet = 1,
    get_balance = 2,
    get_slot = 3,
    get_latest_blockhash = 4,
    call = 5,
};

/// What the operation takes from Lua (see kernel/lua/codec.zig).
pub fn Request(comptime op: Operation) type {
    return switch (op) {
        .set_wallet => KeyInput,
        .call => lua_borsh.Instructions,
        .wallet_create, .get_balance, .get_slot, .get_latest_blockhash => void,
    };
}

/// What the operation hands back to Lua. Slices point into its scratch.
pub fn Result(comptime op: Operation) type {
    return switch (op) {
        .wallet_create => NewWallet,
        .set_wallet => bool,
        .get_balance, .get_slot => i64,
        .get_latest_blockhash, .call => []const u8,
    };
}

/// Run the operation. On failure, `message` says why.
pub fn execute(m: *Machine, comptime op: Operation, request: *const Request(op), s: Scratch, message: *Error) Failure!Result(op) {
    switch (op) {
        .wallet_create => return m.walletCreate(s),
        .set_wallet => return m.setWallet(message, request),
        .get_balance => return m.getBalance(s, message),
        .get_slot => return m.getSlot(s, message),
        .get_latest_blockhash => return base58.encodeAlloc(s, &try m.latestBlockhash(s, message, "solana.get_latest_blockhash")),
        .call => return m.call(s, message, request),
    }
}

const invalid_key = "invalid private_key: expected a 64-byte Solana secret key in base58";

/// set_wallet's input: a 64-byte secret key (seed, then public key) in
/// base58, as Solana wallets export it. Whether the public key half matches
/// the seed is checked when the operation runs.
pub const KeyInput = struct {
    bytes: [Ed25519.SecretKey.encoded_length]u8,

    pub const expected = "a private_key";
    pub const invalid = invalid_key;

    pub fn parse(text: []const u8) ?KeyInput {
        return .{ .bytes = base58.decode(Ed25519.SecretKey.encoded_length, text) orelse return null };
    }
};

/// wallet_create's result, in base58: the 64-byte secret key set_wallet
/// takes, and the address, which is the public key.
pub const NewWallet = struct {
    private_key: []const u8,
    address: []const u8,
};

/// Return a new random wallet. It does not become the active one.
fn walletCreate(m: *Machine, s: Scratch) Failure!NewWallet {
    var key_pair: Ed25519.KeyPair = .generate(m.io);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&key_pair));
    return .{
        .private_key = try base58.encodeAlloc(s, &key_pair.secret_key.toBytes()),
        .address = try base58.encodeAlloc(s, &key_pair.public_key.toBytes()),
    };
}

/// Make the secret key the active wallet and return true. A key whose
/// public half does not follow from its seed leaves the previous wallet
/// active.
fn setWallet(m: *Machine, message: *Error, input: *const KeyInput) Failure!bool {
    var key_pair = Ed25519.KeyPair.generateDeterministic(input.bytes[0..Ed25519.KeyPair.seed_length].*) catch
        return message.fail(invalid_key, .{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&key_pair));
    if (!std.mem.eql(u8, &key_pair.public_key.toBytes(), input.bytes[Ed25519.KeyPair.seed_length..]))
        return message.fail("invalid private_key: its public key does not match its seed", .{});
    m.state.put(keys.wallet, key_pair);
    return true;
}

/// Return the active wallet's balance in lamports, at the node's default
/// commitment.
fn getBalance(m: *Machine, s: Scratch, message: *Error) Failure!i64 {
    const wallet = m.state.ptr(keys.wallet) orelse return message.fail("solana.get_balance requires an active wallet", .{});
    if (!m.node.configured()) return message.fail("solana.get_balance requires an RPC URL", .{});

    const address = try base58.encodeAlloc(s, &wallet.public_key.toBytes());
    const Balance = struct { value: u64 };
    const balance = try m.query(s, message, Balance, "getBalance", .{address}, "getBalance RPC request failed");
    return std.math.cast(i64, balance.value) orelse return message.fail("balance exceeds the Lua integer range", .{});
}

/// Return the slot the node has reached.
fn getSlot(m: *Machine, s: Scratch, message: *Error) Failure!i64 {
    if (!m.node.configured()) return message.fail("solana.get_slot requires an RPC URL", .{});
    const slot = try m.query(s, message, u64, "getSlot", .{}, "getSlot RPC request failed");
    return std.math.cast(i64, slot) orelse return message.fail("slot exceeds the Lua integer range", .{});
}

/// Ask the node for a recent blockhash, which a transaction names to be
/// valid for a while.
fn latestBlockhash(m: *Machine, s: Scratch, message: *Error, comptime op_name: []const u8) Failure!tx.Hash {
    if (!m.node.configured()) return message.fail(op_name ++ " requires an RPC URL", .{});
    const Latest = struct { value: struct { blockhash: []const u8 } };
    const latest = try m.query(s, message, Latest, "getLatestBlockhash", .{}, "getLatestBlockhash RPC request failed");
    return base58.decode(32, latest.value.blockhash) orelse return message.fail("getLatestBlockhash returned an invalid blockhash", .{});
}

/// Sign one transaction running the calls in order, with the active wallet
/// as payer and only signer, against a fresh blockhash, send it, and return
/// its signature, which is its ID.
fn call(m: *Machine, s: Scratch, message: *Error, input: *const lua_borsh.Instructions) Failure![]const u8 {
    const op_name = "solana.call";
    const wallet = m.state.ptr(keys.wallet) orelse return message.fail(op_name ++ " requires an active wallet", .{});
    const blockhash = try m.latestBlockhash(s, message, op_name);

    const raw = tx.encodeSigned(s, wallet, blockhash, input.list) catch |err| return switch (err) {
        error.ScratchFull => error.ScratchFull,
        error.OtherSigner => message.fail(op_name ++ ": only the active wallet can sign", .{}),
        error.TooManyAccounts => message.fail(op_name ++ ": more than {d} accounts", .{tx.max_accounts}),
        error.TooLong => message.fail(op_name ++ ": an instruction is too long", .{}),
        // set_wallet only keeps a key pair whose public key follows from its seed.
        error.SigningFailed => Error.panic(op_name ++ ": the active wallet cannot sign", .{}),
    };
    const encoder = std.base64.standard.Encoder;
    const encoded = encoder.encode(try s.alloc(u8, encoder.calcSize(raw.len)), raw);
    const Encoding = struct { encoding: []const u8 };
    const signature = try m.query(s, message, []const u8, "sendTransaction", .{ encoded, Encoding{ .encoding = "base64" } }, "sendTransaction RPC request failed");
    if (base58.decode(Ed25519.Signature.encoded_length, signature) == null)
        return message.fail("sendTransaction returned an invalid signature", .{});
    return signature;
}

/// One RPC request; a failed request becomes `failure`.
fn query(m: *Machine, s: Scratch, message: *Error, comptime T: type, method: []const u8, params: anytype, comptime failure: []const u8) Failure!T {
    return m.node.call(s, T, method, params) catch |err| switch (err) {
        error.ScratchFull => error.ScratchFull,
        error.RequestFailed => message.fail(failure, .{}),
    };
}

test "Machine: every input and result converts to and from Lua" {
    inline for (comptime std.meta.tags(Operation)) |op| {
        _ = codec.shape(Request(op));
        _ = &struct {
            fn push(co: Lua, result: *const Result(op)) void {
                codec.push(co, Result(op), result);
            }
        }.push;
    }
}

test "KeyInput: parse" {
    const key_pair: Ed25519.KeyPair = try .generateDeterministic(@splat(1));
    var buffer: [128]u8 = undefined;
    const text = base58.encode(&buffer, &key_pair.secret_key.toBytes());
    try std.testing.expectEqual(key_pair.secret_key.toBytes(), KeyInput.parse(text).?.bytes);
    try std.testing.expectEqual(null, KeyInput.parse(text[1..]));
    try std.testing.expectEqual(null, KeyInput.parse("0x1234"));
}
