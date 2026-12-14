//! Solana legacy transactions: compile instructions into a message whose
//! only signer is the fee payer, sign it, and serialize the transaction as
//! sendTransaction takes it.

const std = @import("std");
const Scratch = @import("../Scratch.zig");

pub const Ed25519 = std.crypto.sign.Ed25519;
pub const Pubkey = [32]u8;
pub const Hash = [32]u8;

pub const AccountMeta = struct {
    pubkey: Pubkey,
    signer: bool,
    writable: bool,
};

pub const Instruction = struct {
    program_id: Pubkey,
    accounts: []const AccountMeta,
    data: []const u8,
};

pub const Error = error{
    /// An instruction needs a signature from an account other than the payer.
    OtherSigner,
    /// The instructions name more than `max_accounts` accounts.
    TooManyAccounts,
    /// A list is longer than a compact-u16 length can say.
    TooLong,
    SigningFailed,
} || Scratch.Error;

/// The most accounts a message names: instructions index them with a byte.
pub const max_accounts = 256;

/// The transaction running `instructions`, paid and signed by `payer`, valid
/// while `blockhash` is recent, in scratch memory.
pub fn encodeSigned(s: Scratch, payer: *const Ed25519.KeyPair, blockhash: Hash, instructions: []const Instruction) Error![]const u8 {
    const keys = try accounts(s, payer.public_key.toBytes(), instructions);
    var out: std.Io.Writer.Allocating = .init(s.allocator());
    const w = &out.writer;
    // One signature, filled in once the message after it is written.
    writeLength(w, 1) catch return error.ScratchFull;
    w.splatByteAll(0, Ed25519.Signature.encoded_length) catch return error.ScratchFull;
    writeMessage(w, keys, blockhash, instructions) catch |err| return switch (err) {
        error.WriteFailed => error.ScratchFull,
        else => |other| other,
    };
    const bytes = out.toOwnedSlice() catch return error.ScratchFull;
    const signature = payer.sign(bytes[1 + Ed25519.Signature.encoded_length ..], null) catch return error.SigningFailed;
    bytes[1..][0..Ed25519.Signature.encoded_length].* = signature.toBytes();
    return bytes;
}

/// The accounts a message names, each once, in message order: the payer,
/// the other writable accounts, then the read-only ones.
const Accounts = struct {
    keys: []const Pubkey,
    readonly: u8,
};

fn accounts(s: Scratch, payer: Pubkey, instructions: []const Instruction) Error!Accounts {
    var count: usize = 1;
    for (instructions) |instruction| count += instruction.accounts.len + 1;
    const metas = try s.alloc(AccountMeta, count);
    metas[0] = .{ .pubkey = payer, .signer = true, .writable = true };
    var len: usize = 1;
    for (instructions) |instruction| {
        for (instruction.accounts) |meta| add(metas, &len, meta);
        add(metas, &len, .{ .pubkey = instruction.program_id, .signer = false, .writable = false });
    }
    if (len > max_accounts) return error.TooManyAccounts;
    for (metas[1..len]) |meta| if (meta.signer) return error.OtherSigner;

    // A stable partition keeps the payer first.
    const keys = try s.alloc(Pubkey, len);
    var next: usize = 0;
    for (metas[0..len]) |meta| if (meta.writable) {
        keys[next] = meta.pubkey;
        next += 1;
    };
    const readonly = len - next;
    for (metas[0..len]) |meta| if (!meta.writable) {
        keys[next] = meta.pubkey;
        next += 1;
    };
    return .{ .keys = keys, .readonly = @intCast(readonly) };
}

/// Add `meta` to `metas[0..len]`, or merge it into the entry for its key.
fn add(metas: []AccountMeta, len: *usize, meta: AccountMeta) void {
    for (metas[0..len.*]) |*seen| if (std.mem.eql(u8, &seen.pubkey, &meta.pubkey)) {
        seen.signer = seen.signer or meta.signer;
        seen.writable = seen.writable or meta.writable;
        return;
    };
    metas[len.*] = meta;
    len.* += 1;
}

fn writeMessage(w: *std.Io.Writer, keys: Accounts, blockhash: Hash, instructions: []const Instruction) (Error || std.Io.Writer.Error)!void {
    // Header: signatures required, read-only signers, read-only others.
    try w.writeAll(&.{ 1, 0, keys.readonly });
    try writeLength(w, keys.keys.len);
    for (keys.keys) |key| try w.writeAll(&key);
    try w.writeAll(&blockhash);
    try writeLength(w, instructions.len);
    for (instructions) |instruction| {
        try w.writeByte(indexOf(keys.keys, instruction.program_id));
        try writeLength(w, instruction.accounts.len);
        for (instruction.accounts) |meta| try w.writeByte(indexOf(keys.keys, meta.pubkey));
        try writeLength(w, instruction.data.len);
        try w.writeAll(instruction.data);
    }
}

fn indexOf(keys: []const Pubkey, key: Pubkey) u8 {
    for (keys, 0..) |seen, i| if (std.mem.eql(u8, &seen, &key)) return @intCast(i);
    unreachable;
}

/// A compact-u16: seven bits a byte, least significant first.
fn writeLength(w: *std.Io.Writer, len: usize) (Error || std.Io.Writer.Error)!void {
    var value = std.math.cast(u16, len) orelse return error.TooLong;
    while (value >= 0x80) : (value >>= 7) try w.writeByte(@as(u8, @truncate(value)) | 0x80);
    try w.writeByte(@intCast(value));
}

const testing = std.testing;

fn testKeyPair(byte: u8) !Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(@splat(byte));
}

test "encodeSigned: a System Program transfer" {
    var buffer: [2048]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    const s: Scratch = .init(&scratch_owner);

    const payer = try testKeyPair(1);
    const from = payer.public_key.toBytes();
    const to: Pubkey = @splat(7);
    const system: Pubkey = @splat(0);
    const blockhash: Hash = @splat(9);
    // Transfer (2) of 5 lamports.
    const data = [_]u8{ 2, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0 };
    const metas = [_]AccountMeta{
        .{ .pubkey = from, .signer = true, .writable = true },
        .{ .pubkey = to, .signer = false, .writable = true },
    };
    const transfer: Instruction = .{ .program_id = system, .accounts = &metas, .data = &data };

    const bytes = try encodeSigned(s, &payer, blockhash, &.{transfer});
    try testing.expectEqual(1, bytes[0]);
    const message = bytes[65..];
    var expected: [3 + 1 + 96 + 32 + 1 + 1 + 3 + 1 + 12]u8 = undefined;
    var w: std.Io.Writer = .fixed(&expected);
    try w.writeAll(&.{ 1, 0, 1, 3 });
    try w.writeAll(&from);
    try w.writeAll(&to);
    try w.writeAll(&system);
    try w.writeAll(&blockhash);
    try w.writeAll(&.{ 1, 2, 2, 0, 1, 12 });
    try w.writeAll(&data);
    try testing.expectEqualSlices(u8, &expected, message);
    try Ed25519.Signature.fromBytes(bytes[1..65].*).verify(message, payer.public_key);
}

test "encodeSigned: only the payer signs" {
    var buffer: [2048]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    const s: Scratch = .init(&scratch_owner);
    const payer = try testKeyPair(1);
    const metas = [_]AccountMeta{.{ .pubkey = @splat(7), .signer = true, .writable = false }};
    const instruction: Instruction = .{ .program_id = @splat(3), .accounts = &metas, .data = "" };
    try testing.expectError(error.OtherSigner, encodeSigned(s, &payer, @splat(0), &.{instruction}));
}

test "accounts: each key once, writable before read-only" {
    var buffer: [2048]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    const s: Scratch = .init(&scratch_owner);
    const a: Pubkey = @splat(0xa);
    const b: Pubkey = @splat(0xb);
    const program: Pubkey = @splat(0xc);
    const first = [_]AccountMeta{
        .{ .pubkey = a, .signer = false, .writable = false },
        .{ .pubkey = b, .signer = false, .writable = false },
    };
    const second = [_]AccountMeta{.{ .pubkey = b, .signer = false, .writable = true }};
    const keys = try accounts(s, @splat(1), &.{
        .{ .program_id = program, .accounts = &first, .data = "" },
        .{ .program_id = program, .accounts = &second, .data = "" },
    });
    try testing.expectEqual(2, keys.readonly);
    try testing.expectEqualSlices(Pubkey, &.{ @splat(1), b, a, program }, keys.keys);
}

test "writeLength: compact-u16" {
    var buffer: [8]u8 = undefined;
    inline for (.{
        .{ 0, &[_]u8{0} },
        .{ 0x7f, &[_]u8{0x7f} },
        .{ 0x80, &[_]u8{ 0x80, 0x01 } },
        .{ 0x3fff, &[_]u8{ 0xff, 0x7f } },
        .{ 0xffff, &[_]u8{ 0xff, 0xff, 0x03 } },
    }) |case| {
        var w: std.Io.Writer = .fixed(&buffer);
        try writeLength(&w, case[0]);
        try testing.expectEqualSlices(u8, case[1], w.buffered());
    }
    var w: std.Io.Writer = .fixed(&buffer);
    try testing.expectError(error.TooLong, writeLength(&w, 0x10000));
}
