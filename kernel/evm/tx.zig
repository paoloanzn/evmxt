//! EIP-1559 (type 2) transactions: the field order, the signing hash and the
//! signed encoding sent with eth_sendRawTransaction.

const std = @import("std");
const crypto = @import("../crypto/main.zig");
const eth = @import("eth.zig");
const rlp = @import("rlp.zig");

const Scratch = @import("../Scratch.zig");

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
pub fn encodeSigned(s: Scratch, secp: crypto.Secp256k1, tx: *const Transaction, key: *const eth.PrivateKey) Error![]u8 {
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

    const hash = crypto.keccak256(try envelope(s, fields[0..9]));
    const signature = secp.sign(key, &hash) orelse return error.SigningFailed;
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

test "envelope: unsigned fields in EIP-1559 order" {
    var buffer: [256]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    const s = Scratch.init(&scratch_owner);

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

test "encodeSigned: same bytes as the C kernel" {
    var buffer: [1024]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    const s = Scratch.init(&scratch_owner);
    var region: [1024]u8 = undefined;
    var static_owner: std.heap.FixedBufferAllocator = .init(&region);
    const secp: crypto.Secp256k1 = try .init(.init(&static_owner), &@splat(7));
    defer secp.deinit();

    var key: eth.PrivateKey = .{ .bytes = undefined };
    _ = try std.fmt.hexToBytes(&key.bytes, "4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318");
    var to: eth.Address = undefined;
    _ = try std.fmt.hexToBytes(&to, "833589fcd6edb6e08f4c7c32d4f71b54bda02913");
    var data: [68]u8 = undefined;
    _ = try std.fmt.hexToBytes(&data, "a9059cbb" ++
        "000000000000000000000000000000000000000000000000000000000000dead" ++
        "00000000000000000000000000000000000000000000000000000000000f4240");
    var transaction: Transaction = .{
        .chain_id = 0x2105,
        .nonce = 7,
        .max_priority_fee = 1_000_000,
        .max_fee = 1_000_000_000,
        .gas_limit = 150_000,
        .to = to,
        .data = &data,
    };

    var expected: [180]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "02f8b182210507830f4240843b9aca00830249f094833589fcd6edb6e08f4c7c32d4f71b54bda0291380" ++
        "b844a9059cbb000000000000000000000000000000000000000000000000000000000000dead00000000000000000000000000000000" ++
        "000000000000000000000000000f4240c080a014a64084e81f820ac50670243117e9fd982eb0d6d146e4939ca3164010f531c1a02107" ++
        "9af7776c0f57eeda1816169c4edbed14f81ae78a28ff51aa8c9751032d3e");
    try std.testing.expectEqualSlices(u8, &expected, try encodeSigned(s, secp, &transaction, &key));

    transaction.max_priority_fee = transaction.max_fee + 1;
    try std.testing.expectError(error.PriorityFeeAboveMax, encodeSigned(s, secp, &transaction, &key));
}
