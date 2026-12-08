//! EIP-1559 (type 2) transactions: the field order, the signing hash and the
//! signed encoding sent with eth_sendRawTransaction.

const std = @import("std");
const c = @import("c");
const eth = @import("eth.zig");
const rlp = @import("rlp.zig");
const Scratch = @import("mem.zig").Scratch;

const Keccak256 = std.crypto.hash.sha3.Keccak256;

/// The byte before the RLP list that marks an EIP-1559 transaction.
const transaction_type = 0x02;

pub const AccessEntry = struct {
    address: eth.Address,
    storage_keys: []const eth.Hash = &.{},
};

/// Builds bytes only: the caller supplies a valid nonce and gas settings.
pub const Transaction = struct {
    chain_id: u64,
    nonce: u64,
    /// Wei per gas for the block producer; at most `max_fee`.
    max_priority_fee: eth.Wei,
    /// Wei per gas at most, tip included.
    max_fee: eth.Wei,
    gas_limit: u64,
    /// Null deploys a contract.
    to: ?eth.Address,
    /// Native currency in wei.
    value: eth.Wei = 0,
    data: []const u8 = &.{},
    access_list: []const AccessEntry = &.{},
};

pub const Error = error{
    /// The priority fee is above the maximum fee.
    PriorityFeeAboveMax,
    /// The encoding would not fit in usize.
    Overflow,
    /// secp256k1 could not sign with this key.
    SigningFailed,
} || Scratch.Error;

/// 0x02 followed by the RLP of the signed transaction, in scratch. The
/// signature covers the same bytes with only the first nine fields.
pub fn encodeSigned(s: Scratch, tx: *const Transaction, key: *const eth.PrivateKey) Error![]u8 {
    if (tx.max_priority_fee > tx.max_fee) return error.PriorityFeeAboveMax;

    var fields: [12]rlp.Item = undefined;
    fields[0..9].* = .{
        .{ .uint = tx.chain_id },
        .{ .uint = tx.nonce },
        .{ .uint = tx.max_priority_fee },
        .{ .uint = tx.max_fee },
        .{ .uint = tx.gas_limit },
        .{ .bytes = if (tx.to) |*to| to else &.{} },
        .{ .uint = tx.value },
        .{ .bytes = tx.data },
        try accessList(s, tx.access_list),
    };

    var hash: eth.Hash = undefined;
    Keccak256.hash(try envelope(s, fields[0..9]), &hash, .{});
    const signature = try sign(key, &hash);
    fields[9..12].* = .{ .{ .uint = signature.y_parity }, .{ .uint = signature.r }, .{ .uint = signature.s } };
    return envelope(s, &fields);
}

/// [[address, [storage key, ...]], ...]
fn accessList(s: Scratch, entries: []const AccessEntry) Scratch.Error!rlp.Item {
    const items = try s.alloc(rlp.Item, entries.len);
    for (items, entries) |*item, *entry| {
        const keys = try s.alloc(rlp.Item, entry.storage_keys.len);
        for (keys, entry.storage_keys) |*key, *storage_key| key.* = .{ .bytes = storage_key };
        const pair = try s.alloc(rlp.Item, 2);
        pair[0..2].* = .{ .{ .bytes = &entry.address }, .{ .list = keys } };
        item.* = .{ .list = pair };
    }
    return .{ .list = items };
}

fn envelope(s: Scratch, fields: []const rlp.Item) Error![]u8 {
    const list: rlp.Item = .{ .list = fields };
    const size = rlp.encodedSize(&list) catch |err| switch (err) {
        error.Overflow => return error.Overflow,
        error.TooDeep => unreachable, // the access list is the deepest field, at depth 3
    };
    const out = try s.alloc(u8, std.math.add(usize, 1, size) catch return error.Overflow);
    out[0] = transaction_type;
    _ = rlp.encode(&list, out[1..]) catch unreachable;
    return out;
}

const Signature = struct {
    y_parity: u1,
    r: u256,
    s: u256,
};

fn sign(key: *const eth.PrivateKey, hash: *const eth.Hash) error{SigningFailed}!Signature {
    var r: [32]u8 = undefined;
    var s: [32]u8 = undefined;
    var y_parity: c_int = 0;
    if (c.sign_hash(&key.bytes, hash, &r, &s, &y_parity) != 0) return error.SigningFailed;
    return .{
        .y_parity = @intCast(y_parity),
        .r = std.mem.readInt(u256, &r, .big),
        .s = std.mem.readInt(u256, &s, .big),
    };
}

test "encodes the unsigned fields in EIP-1559 order" {
    var buffer: [256]u8 = undefined;
    var scratch_buffer: @import("mem.zig").ScratchBuffer = .init(&buffer);
    const s = scratch_buffer.scratch();

    // An all-zero contract deployment on chain 1: nine fields, the last an
    // empty access list.
    const zero = try envelope(s, &.{
        .{ .uint = 1 },   .{ .uint = 0 }, .{ .uint = 0 },   .{ .uint = 0 },          .{ .uint = 0 },
        .{ .bytes = "" }, .{ .uint = 0 }, .{ .bytes = "" }, try accessList(s, &.{}),
    });
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0xc9, 0x01, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0xc0 }, zero);

    const list = try accessList(s, &.{.{ .address = @splat(0x11), .storage_keys = &.{@splat(0x22)} }});
    var out: [128]u8 = undefined;
    const encoded = try rlp.encode(&list, &out);
    // [[0x11 * 20, [0x22 * 32]]]: 1 + (1 + 21 + (1 + 33)) bytes of lists and strings.
    try std.testing.expectEqualSlices(u8, &.{ 0xf8, 0x38, 0xf7, 0x94 }, encoded[0..4]);
    try std.testing.expectEqual(2 + 1 + 21 + 1 + 33, encoded.len);
}

test "rejects a priority fee above the maximum fee" {
    var buffer: [256]u8 = undefined;
    var scratch_buffer: @import("mem.zig").ScratchBuffer = .init(&buffer);
    const key: eth.PrivateKey = .{ .bytes = @splat(1) };
    try std.testing.expectError(error.PriorityFeeAboveMax, encodeSigned(scratch_buffer.scratch(), &.{
        .chain_id = 1,
        .nonce = 0,
        .max_priority_fee = 2,
        .max_fee = 1,
        .gas_limit = 21000,
        .to = null,
    }, &key));
}
