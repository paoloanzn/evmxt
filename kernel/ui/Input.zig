//! What a Backend read from the OS in one poll, for every window: pointer
//! and keys, as raw events the UI core turns into widget events. A window
//! is named by its slot, which the core gave the Backend when it opened it.

const std = @import("std");

const Input = @This();

events: [max_events]Event = undefined,
count: u32 = 0,

pub const max_events = 256;

pub const Key = enum { backspace, delete, enter, escape, tab, left, right, home, end };

pub const Button = enum { left, right, middle };

/// Headless only: what a script does to a widget, named by its id.
pub const Action = enum { click, type, submit, choose, toggle };

pub const Event = union(enum) {
    pointer_move: struct { window: u32, x: f32, y: f32 },
    pointer_down: struct { window: u32, x: f32, y: f32, button: Button },
    pointer_up: struct { window: u32, x: f32, y: f32, button: Button },
    /// Positive `dy` scrolls the content up, like a wheel turned away.
    wheel: struct { window: u32, dy: f32 },
    /// Typed text, UTF-8.
    text: struct { window: u32, bytes: [32]u8, len: u8 },
    key: struct { window: u32, key: Key },
    resize: struct { window: u32, width: f32, height: f32 },
    /// The person asked to close the window.
    close: struct { window: u32 },
    /// Act on the widget with `id` (and list position `index`, or 0 for
    /// the first) as a person would. Only Headless sends it.
    act: struct {
        window: u32,
        action: Action,
        id: [64]u8,
        id_len: u8,
        index: u32,
        text: [256]u8,
        text_len: u16,
    },

    pub fn window(e: *const Event) u32 {
        return switch (e.*) {
            inline else => |payload| payload.window,
        };
    }
};

/// Add an event; when full, the oldest events win and this one is dropped.
pub fn add(input: *Input, event: Event) void {
    if (input.count == max_events) return;
    input.events[input.count] = event;
    input.count += 1;
}

pub fn slice(input: *const Input) []const Event {
    return input.events[0..input.count];
}

test "Input: events keep their window" {
    var input: Input = .{};
    input.add(.{ .wheel = .{ .window = 3, .dy = 1 } });
    try std.testing.expectEqual(3, input.slice()[0].window());
}
