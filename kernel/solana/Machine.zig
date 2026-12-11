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
const rpc = @import("../rpc/main.zig");
const tx = @import("tx.zig");

const Ed25519 = tx.Ed25519;
const ErrorMessage = @import("../ErrorMessage.zig");
const Key = datastruct.Key;
const Lua = lua.Lua;
const Scratch = @import("../Scratch.zig");
const Static = @import("../Static.zig");

const Machine = @This();

io: std.Io,
node: rpc.HttpClient,
state: datastruct.Store(.{keys}),

pub const name = "solana";

pub const Error = ErrorMessage.Error || Scratch.Error;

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
    send_transaction = 5,
};

/// What the operation takes from Lua (see kernel/lua/codec.zig).
pub fn Request(comptime op: Operation) type {
    return switch (op) {
        .set_wallet => KeyInput,
        .send_transaction => TransactionInput,
        .wallet_create, .get_balance, .get_slot, .get_latest_blockhash => void,
    };
}

/// What the operation hands back to Lua. Slices point into its scratch.
pub fn Result(comptime op: Operation) type {
    return switch (op) {
        .wallet_create => NewWallet,
        .set_wallet => bool,
        .get_balance, .get_slot => i64,
        .get_latest_blockhash, .send_transaction => []const u8,
    };
}

/// Run the operation. On failure, `message` says why.
pub fn execute(m: *Machine, comptime op: Operation, request: *const Request(op), s: Scratch, message: *ErrorMessage) Error!Result(op) {
    switch (op) {
        .wallet_create => return m.walletCreate(s),
        .set_wallet => return m.setWallet(message, request),
        .get_balance => return m.getBalance(s, message),
        .get_slot => return m.getSlot(s, message),
        .get_latest_blockhash => return base58.encodeAlloc(s, &try m.latestBlockhash(s, message, "solana.get_latest_blockhash")),
        .send_transaction => return m.sendTransaction(s, message, request),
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

/// send_transaction's input: a Transaction object (lua-lib/transaction.lua),
/// a list of instructions run in order in one transaction that the active
/// wallet pays for and signs.
pub const TransactionInput = struct {
    instructions: []const tx.Instruction,

    pub const lua_class: codec.Class = .{ .module = "lua-lib.transaction", .name = "Transaction" };

    const op_name = "solana.send_transaction";

    /// Read `data.instructions`: each `{ program_id, accounts, data }`, with
    /// each account `{ pubkey, signer, writable }` and keys in base58.
    pub fn fromLua(co: Lua, _: c_int, data: c_int, s: Scratch, message: *ErrorMessage) Error!TransactionInput {
        if (!co.isTable(data)) return message.fail(op_name ++ " requires a Transaction", .{});
        if (!co.checkStack(4)) return message.fail(op_name ++ ": Lua stack overflow", .{});
        const top = co.getTop();
        defer co.setTop(top);

        if (co.rawGetField(data, "instructions") != .table) return message.fail("invalid Transaction: instructions must be a list", .{});
        const list = co.getTop();
        const count = co.rawLen(list);
        if (count == 0) return message.fail("invalid Transaction: it has no instructions", .{});
        const instructions = try s.alloc(tx.Instruction, std.math.cast(usize, count) orelse return error.ScratchFull);
        for (instructions, 1..) |*instruction, n| {
            if (co.rawGetIndex(list, @intCast(n)) != .table) return message.fail("invalid Transaction: instruction {d} must be a table", .{n});
            const entry = co.getTop();
            instruction.program_id = try readPubkey(co, entry, "program_id", message, n);
            if (co.rawGetField(entry, "data") != .string) return message.fail("invalid Transaction: instruction {d} data must be a string", .{n});
            const bytes = co.stringAt(-1).?;
            const copy = try s.alloc(u8, bytes.len);
            @memcpy(copy, bytes);
            instruction.data = copy;
            co.pop(1);

            if (co.rawGetField(entry, "accounts") != .table) return message.fail("invalid Transaction: instruction {d} accounts must be a list", .{n});
            const metas_index = co.getTop();
            const metas = try s.alloc(tx.AccountMeta, std.math.cast(usize, co.rawLen(metas_index)) orelse return error.ScratchFull);
            for (metas, 1..) |*meta, a| {
                if (co.rawGetIndex(metas_index, @intCast(a)) != .table) return message.fail("invalid Transaction: instruction {d} account {d} must be a table", .{ n, a });
                const account = co.getTop();
                meta.pubkey = try readPubkey(co, account, "pubkey", message, n);
                meta.signer = try readFlag(co, account, "signer", message, n);
                meta.writable = try readFlag(co, account, "writable", message, n);
                co.pop(1);
            }
            instruction.accounts = metas;
            co.setTop(entry - 1);
        }
        return .{ .instructions = instructions };
    }

    fn readPubkey(co: Lua, table: c_int, comptime field: [:0]const u8, message: *ErrorMessage, n: usize) Error!tx.Pubkey {
        _ = co.rawGetField(table, field);
        defer co.pop(1);
        return base58.decode(32, co.stringAt(-1) orelse "") orelse
            return message.fail("invalid Transaction: instruction {d} " ++ field ++ " must be a base58 public key", .{n});
    }

    fn readFlag(co: Lua, table: c_int, comptime field: [:0]const u8, message: *ErrorMessage, n: usize) Error!bool {
        _ = co.rawGetField(table, field);
        defer co.pop(1);
        if (!co.isBoolean(-1)) return message.fail("invalid Transaction: instruction {d} account " ++ field ++ " must be a boolean", .{n});
        return co.toBoolean(-1);
    }
};

/// wallet_create's result, in base58: the 64-byte secret key set_wallet
/// takes, and the address, which is the public key.
pub const NewWallet = struct {
    private_key: []const u8,
    address: []const u8,
};

/// Return a new random wallet. It does not become the active one.
fn walletCreate(m: *Machine, s: Scratch) Error!NewWallet {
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
fn setWallet(m: *Machine, message: *ErrorMessage, input: *const KeyInput) Error!bool {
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
fn getBalance(m: *Machine, s: Scratch, message: *ErrorMessage) Error!i64 {
    const wallet = m.state.ptr(keys.wallet) orelse return message.fail("solana.get_balance requires an active wallet", .{});
    if (!m.node.configured()) return message.fail("solana.get_balance requires an RPC URL", .{});

    const address = try base58.encodeAlloc(s, &wallet.public_key.toBytes());
    const Balance = struct { value: u64 };
    const balance = try m.query(s, message, Balance, "getBalance", .{address}, "getBalance RPC request failed");
    return std.math.cast(i64, balance.value) orelse return message.fail("Balance exceeds the Lua integer range", .{});
}

/// Return the slot the node has reached.
fn getSlot(m: *Machine, s: Scratch, message: *ErrorMessage) Error!i64 {
    if (!m.node.configured()) return message.fail("solana.get_slot requires an RPC URL", .{});
    const slot = try m.query(s, message, u64, "getSlot", .{}, "getSlot RPC request failed");
    return std.math.cast(i64, slot) orelse return message.fail("Slot exceeds the Lua integer range", .{});
}

/// Ask the node for a recent blockhash, which a transaction names to be
/// valid for a while.
fn latestBlockhash(m: *Machine, s: Scratch, message: *ErrorMessage, comptime op_name: []const u8) Error!tx.Hash {
    if (!m.node.configured()) return message.fail(op_name ++ " requires an RPC URL", .{});
    const Latest = struct { value: struct { blockhash: []const u8 } };
    const latest = try m.query(s, message, Latest, "getLatestBlockhash", .{}, "getLatestBlockhash RPC request failed");
    return base58.decode(32, latest.value.blockhash) orelse return message.fail("getLatestBlockhash returned an invalid blockhash", .{});
}

/// Sign a transaction running the instructions with the active wallet as
/// payer and only signer, against a fresh blockhash, send it, and return
/// its signature, which is its ID.
fn sendTransaction(m: *Machine, s: Scratch, message: *ErrorMessage, input: *const TransactionInput) Error![]const u8 {
    const op_name = "solana.send_transaction";
    const wallet = m.state.ptr(keys.wallet) orelse return message.fail(op_name ++ " requires an active wallet", .{});
    const blockhash = try m.latestBlockhash(s, message, op_name);

    const raw = tx.encodeSigned(s, wallet, blockhash, input.instructions) catch |err| return switch (err) {
        error.ScratchFull => error.ScratchFull,
        error.OtherSigner => message.fail(op_name ++ ": only the active wallet can sign", .{}),
        error.TooManyAccounts => message.fail(op_name ++ ": more than {d} accounts", .{tx.max_accounts}),
        error.TooLong => message.fail(op_name ++ ": an instruction is too long", .{}),
        error.SigningFailed => message.fail(op_name ++ ": signing failed", .{}),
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
fn query(m: *Machine, s: Scratch, message: *ErrorMessage, comptime T: type, method: []const u8, params: anytype, comptime failure: []const u8) Error!T {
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
