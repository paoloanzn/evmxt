//! Why something failed. Every failure in stx goes through one Diagnostic:
//! the code that fails records the reason with `fail` and returns
//! `error.Failed`, and the run reports it once with `report`, as
//!
//!     stx: error: <text>
//!
//! A failure's `severity` decides what it does. Today every failure is
//! `fatal`: it stops the program. A failure a program can recover from,
//! such as an order a window sends being refused, becomes a new Severity
//! here, and only the code that reads `severity` changes.
//!
//! The threads of one run share an `Outcome`: the first fatal Diagnostic
//! stops the run, and the ones that follow from it are dropped.

const std = @import("std");

const Diagnostic = @This();

severity: Severity = .fatal,
buffer: [2048]u8 = undefined,
text: []const u8 = "",

pub const Error = error{Failed};

pub const Severity = enum {
    /// The program stops.
    fatal,

    /// How `report` names it.
    pub fn label(severity: Severity) []const u8 {
        return switch (severity) {
            .fatal => "error",
        };
    }
};

/// Record the reason, truncated to the buffer, and return the error.
pub fn fail(d: *Diagnostic, comptime format: []const u8, args: anytype) Error {
    d.set(format, args);
    return error.Failed;
}

/// Record the reason, for code that reports it rather than returning it.
pub fn set(d: *Diagnostic, comptime format: []const u8, args: anytype) void {
    var writer: std.Io.Writer = .fixed(&d.buffer);
    writer.print(format, args) catch {};
    d.text = writer.buffered();
    d.severity = .fatal;
}

/// Print the reason to stderr as one "stx: error:" line.
pub fn report(d: *const Diagnostic, io: std.Io) void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    writer.interface.print("stx: {s}: {s}\n", .{ d.severity.label(), d.text }) catch return;
    writer.interface.flush() catch return;
}

/// Record and report a failure in one step, where nothing else handles it.
pub fn print(io: std.Io, comptime format: []const u8, args: anytype) void {
    var d: Diagnostic = .{};
    d.set(format, args);
    d.report(io);
}

/// How one run ends, shared by its threads.
pub const Outcome = struct {
    /// Set once, by the first fatal failure.
    stopped: std.atomic.Value(bool) = .init(false),
    /// That failure. Read only after `stopped` is seen set.
    first: Diagnostic = .{},

    /// Keep `d` if it is the first fatal failure of the run. Returns
    /// whether the run must stop, which is true for every fatal one.
    pub fn record(o: *Outcome, d: *const Diagnostic) bool {
        switch (d.severity) {
            .fatal => {
                if (o.stopped.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
                    o.first.severity = d.severity;
                    @memcpy(o.first.buffer[0..d.text.len], d.text);
                    o.first.text = o.first.buffer[0..d.text.len];
                }
                return true;
            },
        }
    }

    /// Record a failure written here, as `record` does.
    pub fn fail(o: *Outcome, comptime format: []const u8, args: anytype) void {
        var d: Diagnostic = .{};
        d.set(format, args);
        _ = o.record(&d);
    }

    pub fn isStopped(o: *const Outcome) bool {
        return o.stopped.load(.acquire);
    }

    /// Report the failure that stopped the run, if any. Returns whether
    /// the run succeeded.
    pub fn finish(o: *const Outcome, io: std.Io) bool {
        if (!o.isStopped()) return true;
        o.first.report(io);
        return false;
    }
};

test "Diagnostic: fail records the text" {
    var d: Diagnostic = .{};
    try std.testing.expectEqual(error.Failed, d.fail("{s} requires {d}", .{ "call", 2 }));
    try std.testing.expectEqualStrings("call requires 2", d.text);
    try std.testing.expectEqual(.fatal, d.severity);
}

test "Diagnostic: a long text is truncated to the buffer" {
    var d: Diagnostic = .{};
    try std.testing.expectEqual(error.Failed, d.fail("{s}", .{@as([4096]u8, @splat('x'))}));
    try std.testing.expectEqual(d.buffer.len, d.text.len);
}

test "Outcome: the first fatal failure is kept" {
    var outcome: Outcome = .{};
    try std.testing.expect(!outcome.isStopped());
    outcome.fail("first {d}", .{1});
    outcome.fail("second", .{});
    try std.testing.expect(outcome.isStopped());
    try std.testing.expectEqualStrings("first 1", outcome.first.text);
}
