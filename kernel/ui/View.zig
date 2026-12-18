//! A window's view, compiled once and then filled with values on every
//! update, as `Call.compile` fixes a call's layout once and each call
//! supplies only values.
//!
//! lua-lib/ui/compiler.lua flattens a tree of widgets into a list of
//! nodes. `pack` turns that list into `Node`s: each widget's kind, its
//! fixed text and the slots its values come from. A slot is a key of the
//! values table: a name, or a position inside an `each` element. `apply`
//! reads only those slots and writes a `Frame`: the widgets to draw, with
//! every text resolved and every `each` and `when` expanded. The UI thread
//! draws Frames; it never reads Lua.
//!
//! lua-lib/extensions/view.zig packs a view into a Lua userdata: a
//! `Header`, the nodes, then their text. Its user value is the list of
//! slot names, as Lua strings, so that `apply` looks a name up without
//! hashing it again.

const std = @import("std");
const lua = @import("../lua/main.zig");

const Diagnostic = @import("../Diagnostic.zig");
const Lua = lua.Lua;

const View = @This();

nodes: []const Node,
/// The literal text the nodes point into.
pool: []const u8,

pub const Error = Diagnostic.Error;

pub const Kind = enum(u8) {
    column,
    row,
    text,
    number,
    button,
    input,
    toggle,
    select,
    table,
    spacer,
    separator,
    /// Its child, once per element of a list slot.
    each,
    /// Its child, when a slot is truthy.
    when,
};

/// Text in a pool: `off` and `len` bytes.
pub const Str = extern struct {
    off: u32 = 0,
    len: u32 = 0,
};

/// Where a value comes from: nowhere, a field of the values (or of the
/// current `each` element), or a position in the current element.
pub const Slot = extern struct {
    from: From = .none,
    /// The name's position in the view's slot names, or the position in
    /// the element, from 1.
    index: u32 = 0,

    pub const From = enum(u8) { none, name, index };
};

/// The extension and the kernel are built apart, so a Node's layout is
/// fixed.
pub const Node = extern struct {
    kind: Kind,
    /// Nodes in this subtree, itself included: the next sibling is at
    /// its index plus `size`.
    size: u32 = 1,
    /// The widget's id, which its events carry.
    id: Str = .{},
    /// Literal text: a text's words, a button's or toggle's label, an
    /// input's placeholder, a select's options or a table's column
    /// titles (both separated by `separator`).
    text: Str = .{},
    /// The slot of the widget's value, or a list's elements.
    value: Slot = .{},
    /// The slot that disables a widget, or that a `when` tests.
    flag: Slot = .{},
    /// A number's decimals, or -1 to show it as it is.
    decimals: i8 = -1,
    /// A number's prefix and suffix.
    prefix: Str = .{},
    suffix: Str = .{},
    /// A gap, a height or a depth, by kind; 0 for the default.
    hint: f32 = 0,
};

/// Separates the options of a select and the titles of a table.
pub const separator: u8 = 0x1f;

/// The metatable of a compiled view's userdata.
pub const metatable = "stx.view";

/// The start of a compiled view's userdata.
pub const Header = extern struct {
    count: u32,
    pool_len: u32,
};

/// The most nodes and literal bytes of one view.
pub const max_nodes = 1024;
pub const max_pool = 16 * 1024;

/// What `pack` writes into before the result is copied into Lua.
pub const Builder = struct {
    nodes: [max_nodes]Node = undefined,
    count: u32 = 0,
    pool: [max_pool]u8 = undefined,
    pool_len: u32 = 0,

    fn intern(b: *Builder, bytes: []const u8) ?Str {
        if (bytes.len > max_pool - b.pool_len) return null;
        const at = b.pool_len;
        @memcpy(b.pool[at..][0..bytes.len], bytes);
        b.pool_len += @intCast(bytes.len);
        return .{ .off = at, .len = @intCast(bytes.len) };
    }
};

/// Pack the flat nodes at `nodes`, made by lua-lib/ui/compiler.lua, into
/// `b`, adding each slot name to the table at `keys` (`keys[i] = name`
/// and `keys[name] = i`). It checks only what `apply` needs to read them
/// safely: known kinds, subtrees that nest, and the types of the fields.
/// The compiler checks what makes a view sensible.
pub fn pack(b: *Builder, l: Lua, nodes: c_int, keys: c_int, message: *Diagnostic) Error!View {
    b.count = 0;
    b.pool_len = 0;
    const list = l.absIndex(nodes);
    const keys_at = l.absIndex(keys);
    if (!l.isTable(list)) return message.fail("a view must be a list of nodes made by lua-lib.ui.compiler", .{});
    const count = l.rawLen(list);
    if (count > max_nodes) return message.fail("the view has more than {d} widgets", .{max_nodes});
    if (!l.checkStack(4)) return message.fail("Lua stack overflow", .{});
    for (1..count + 1) |i| {
        _ = l.rawGetIndex(list, @intCast(i));
        defer l.pop(1);
        const at = l.getTop();
        if (!l.isTable(at)) return message.fail("node {d} must be a table", .{i});
        var node: Node = .{ .kind = undefined };
        _ = l.rawGetField(at, "kind");
        node.kind = std.meta.stringToEnum(Kind, l.stringAt(-1) orelse "") orelse {
            l.pop(1);
            return message.fail("node {d} has no widget kind", .{i});
        };
        l.pop(1);
        _ = l.rawGetField(at, "size");
        const size = l.toInteger(-1) orelse 0;
        l.pop(1);
        if (size < 1 or size > count - i + 1) return message.fail("node {d}: size must count its subtree", .{i});
        node.size = @intCast(size);
        node.id = try texts(b, l, at, "id", i, message);
        node.text = try texts(b, l, at, "text", i, message);
        node.value = try slot(l, at, keys_at, "value", i, message);
        node.flag = try slot(l, at, keys_at, "flag", i, message);
        node.prefix = try texts(b, l, at, "prefix", i, message);
        node.suffix = try texts(b, l, at, "suffix", i, message);
        if (try number(l, at, "decimals", i, message)) |d| {
            if (d != @floor(d) or d < 0 or d > 18) return message.fail("node {d}: decimals must be an integer from 0 to 18", .{i});
            node.decimals = @intFromFloat(d);
        }
        node.hint = @floatCast(try number(l, at, "hint", i, message) orelse 0);
        b.nodes[b.count] = node;
        b.count += 1;
    }
    // apply walks a subtree from its first node to its size: each one must
    // end inside its parent, and the first one must hold the rest.
    const all = b.nodes[0..b.count];
    if (all.len != 0 and all[0].size != all.len) return message.fail("node 1: size must count every node", .{});
    for (all, 0..) |*parent, at| {
        var child = at + 1;
        while (child < at + parent.size) : (child += all[child].size) {
            if (child + all[child].size > at + parent.size) return message.fail("node {d} ends past its parent", .{child + 1});
        }
    }
    return .{ .nodes = all, .pool = b.pool[0..b.pool_len] };
}

/// A string field, or a list of strings joined with `separator`.
fn texts(b: *Builder, l: Lua, node: c_int, field: [:0]const u8, i: usize, message: *Diagnostic) Error!Str {
    defer l.pop(1);
    switch (l.rawGetField(node, field)) {
        .nil => return .{},
        .string => return b.intern(l.stringAt(-1).?) orelse message.fail("the view's text is longer than {d} bytes", .{max_pool}),
        .table => {
            const start = b.pool_len;
            for (1..l.rawLen(-1) + 1) |n| {
                defer l.pop(1);
                _ = l.rawGetIndex(-1, @intCast(n));
                const item = l.stringAt(-1) orelse return message.fail("node {d}: {s} must be a string or a list of strings", .{ i, field });
                if (n > 1) _ = b.intern(&.{separator}) orelse return message.fail("the view's text is longer than {d} bytes", .{max_pool});
                _ = b.intern(item) orelse return message.fail("the view's text is longer than {d} bytes", .{max_pool});
            }
            return .{ .off = start, .len = b.pool_len - start };
        },
        else => return message.fail("node {d}: {s} must be a string or a list of strings", .{ i, field }),
    }
}

/// A slot name, added to the slot names at `keys`, or a position from 1.
fn slot(l: Lua, node: c_int, keys: c_int, field: [:0]const u8, i: usize, message: *Diagnostic) Error!Slot {
    defer l.pop(1);
    switch (l.rawGetField(node, field)) {
        .nil => return .{},
        .string => {
            l.pushValue(-1);
            if (l.rawGet(keys) == .number) {
                defer l.pop(1);
                return .{ .from = .name, .index = @intCast(l.toInteger(-1).?) };
            }
            l.pop(1);
            const at = l.rawLen(keys) + 1;
            l.pushValue(-1);
            l.rawSetIndex(keys, @intCast(at));
            l.pushValue(-1);
            l.pushInteger(@intCast(at));
            l.rawSet(keys);
            return .{ .from = .name, .index = @intCast(at) };
        },
        .number => if (l.isInteger(-1) and l.toInteger(-1).? >= 1 and l.toInteger(-1).? <= std.math.maxInt(u32))
            return .{ .from = .index, .index = @intCast(l.toInteger(-1).?) },
        else => {},
    }
    return message.fail("node {d}: {s} must be a slot name or a position from 1", .{ i, field });
}

fn number(l: Lua, node: c_int, field: [:0]const u8, i: usize, message: *Diagnostic) Error!?f64 {
    defer l.pop(1);
    return switch (l.rawGetField(node, field)) {
        .nil => null,
        .number => l.toNumber(-1).?,
        else => message.fail("node {d}: {s} must be a number", .{ i, field }),
    };
}

/// One widget to draw, its values resolved.
pub const Item = struct {
    kind: Kind,
    /// Items in this subtree, itself included.
    size: u32 = 1,
    /// Tells widgets apart across frames: the id and the list positions
    /// it sits at.
    key: u64 = 0,
    id: []const u8 = "",
    /// The position in the innermost `each` list, from 1, or 0.
    index: u32 = 0,
    /// What it shows: words, a label, a formatted number, an input's text.
    text: []const u8 = "",
    /// A placeholder, options or column titles.
    aux: []const u8 = "",
    /// Disabled, or a toggle's state.
    flag: bool = false,
    /// A select's chosen option, or -1.
    choice: i32 = -1,
    hint: f32 = 0,
    /// A table's cells, row by row.
    cells: []const Cell = &.{},
};

/// One value of a table, as text.
pub const Cell = struct {
    /// Its row and column, from 1.
    row: u32,
    column: u32,
    text: []const u8,
};

/// A view filled with values: what one window shows. Its texts point into
/// the FrameBuffer that holds it.
pub const Frame = struct {
    items: []Item = &.{},
    /// Of everything the Frame shows: equal Frames have equal hashes.
    hash: u64 = 0,
    /// Counts the frames a window published, so readers see a new one.
    serial: u64 = 0,
};

/// Where `apply` writes a Frame.
pub const FrameBuffer = struct {
    items: [max_items]Item = undefined,
    cells: [max_cells]Cell = undefined,
    pool: [max_frame_pool]u8 = undefined,
    frame: Frame = .{},

    pub const max_items = 16 * 1024;
    pub const max_cells = 32 * 1024;
    pub const max_frame_pool = 512 * 1024;
};

const Writer = struct {
    out: *FrameBuffer,
    count: u32 = 0,
    cell_count: u32 = 0,
    pool_len: u32 = 0,
    view: View,
    l: Lua,
    /// The index of the view's slot names.
    keys: c_int,
    message: *Diagnostic,

    fn add(w: *Writer, item: Item) Error!u32 {
        if (w.count == FrameBuffer.max_items) return w.message.fail("the view shows more than {d} widgets", .{FrameBuffer.max_items});
        w.out.items[w.count] = item;
        w.count += 1;
        return w.count - 1;
    }

    fn intern(w: *Writer, bytes: []const u8) Error![]const u8 {
        if (bytes.len > FrameBuffer.max_frame_pool - w.pool_len) return w.message.fail("the view shows more than {d} KiB of text", .{FrameBuffer.max_frame_pool >> 10});
        const at = w.pool_len;
        @memcpy(w.out.pool[at..][0..bytes.len], bytes);
        w.pool_len += @intCast(bytes.len);
        return w.out.pool[at..w.pool_len];
    }

    fn copy(w: *Writer, s: Str) Error![]const u8 {
        return w.intern(w.view.pool[s.off..][0..s.len]);
    }

    /// Push the slot's value from the scope table at `scope`.
    fn push(w: *Writer, s: Slot, scope: c_int) void {
        if (s.from == .none or !w.l.isTable(scope)) return w.l.pushNil();
        switch (s.from) {
            .none => unreachable,
            .name => {
                _ = w.l.rawGetIndex(w.keys, s.index);
                _ = w.l.rawGet(scope);
            },
            .index => _ = w.l.rawGetIndex(scope, s.index),
        }
    }

    /// The value on top of the stack as text, the way a text shows it.
    fn valueText(w: *Writer, node: *const Node) Error![]const u8 {
        const l = w.l;
        var buffer: [64]u8 = undefined;
        const start = w.pool_len;
        if (node.prefix.len != 0) _ = try w.copy(node.prefix);
        switch (l.typeOf(-1)) {
            .nil => {},
            .string => _ = try w.intern(l.stringAt(-1).?),
            .boolean => _ = try w.intern(if (l.toBoolean(-1)) "true" else "false"),
            .number => {
                const text = if (node.decimals >= 0)
                    formatFixed(&buffer, l.toNumber(-1).?, @intCast(node.decimals))
                else if (l.isInteger(-1))
                    std.fmt.bufPrint(&buffer, "{d}", .{l.toInteger(-1).?}) catch unreachable
                else
                    std.fmt.bufPrint(&buffer, "{d}", .{l.toNumber(-1).?}) catch "?";
                _ = try w.intern(text);
            },
            else => _ = try w.intern("?"),
        }
        if (node.suffix.len != 0) _ = try w.copy(node.suffix);
        return w.out.pool[start..w.pool_len];
    }

    fn emitAll(w: *Writer, first: u32, end: u32, scope: c_int, key: u64, index: u32) Error!void {
        var at = first;
        while (at < end) : (at += w.view.nodes[at].size) try w.emit(at, scope, key, index);
    }

    fn emit(w: *Writer, at: u32, scope: c_int, key: u64, index: u32) Error!void {
        const n = &w.view.nodes[at];
        const l = w.l;
        if (!l.checkStack(6)) return w.message.fail("the view is nested too deeply", .{});
        const top = l.getTop();
        defer l.setTop(top);
        const item_key = std.hash.Wyhash.hash(key, std.mem.asBytes(&at));
        switch (n.kind) {
            .when => {
                w.push(n.flag, scope);
                if (l.toBoolean(-1)) try w.emitAll(at + 1, at + n.size, scope, key, index);
                return;
            },
            .each => {
                w.push(n.value, scope);
                const elements = l.getTop();
                if (!l.isTable(elements)) return;
                const count = l.rawLen(elements);
                for (1..count + 1) |i| {
                    _ = l.rawGetIndex(elements, @intCast(i));
                    const element = l.getTop();
                    const element_key = std.hash.Wyhash.hash(item_key, std.mem.asBytes(&i));
                    try w.emitAll(at + 1, at + n.size, element, element_key, @intCast(i));
                    l.setTop(elements);
                }
                return;
            },
            else => {},
        }

        var item: Item = .{ .kind = n.kind, .key = item_key, .index = index, .hint = n.hint };
        item.id = try w.copy(n.id);
        if (n.id.len != 0) item.key = std.hash.Wyhash.hash(key, item.id);
        w.push(n.flag, scope);
        item.flag = l.toBoolean(-1);
        l.pop(1);
        switch (n.kind) {
            .text => {
                if (n.value.from == .none) {
                    item.text = try w.copy(n.text);
                } else {
                    w.push(n.value, scope);
                    item.text = try w.valueText(n);
                }
            },
            .number, .input => {
                w.push(n.value, scope);
                item.text = try w.valueText(n);
                item.aux = try w.copy(n.text);
            },
            .button => item.text = try w.copy(n.text),
            .toggle => {
                item.text = try w.copy(n.text);
                w.push(n.value, scope);
                item.flag = l.toBoolean(-1);
            },
            .select => {
                item.aux = try w.copy(n.text);
                w.push(n.value, scope);
                if (l.stringAt(-1)) |chosen| {
                    var options = std.mem.splitScalar(u8, item.aux, separator);
                    var i: i32 = 0;
                    while (options.next()) |option| : (i += 1) {
                        if (std.mem.eql(u8, option, chosen)) item.choice = i;
                    }
                }
            },
            .table => {
                item.aux = try w.copy(n.text);
                item.cells = try w.cells(n, scope);
            },
            .column, .row, .spacer, .separator => {},
            .each, .when => unreachable,
        }
        l.setTop(top);
        const item_at = try w.add(item);
        switch (n.kind) {
            .column, .row => try w.emitAll(at + 1, at + n.size, scope, item.key, index),
            else => {},
        }
        w.out.items[item_at].size = w.count - item_at;
    }

    /// A table's rows, a list of lists, as one cell per value.
    fn cells(w: *Writer, n: *const Node, scope: c_int) Error![]const Cell {
        const l = w.l;
        const first = w.cell_count;
        w.push(n.value, scope);
        const rows = l.getTop();
        if (!l.isTable(rows)) return &.{};
        const row_count = l.rawLen(rows);
        for (1..row_count + 1) |r| {
            _ = l.rawGetIndex(rows, @intCast(r));
            const row = l.getTop();
            if (l.isTable(row)) {
                const cell_count = l.rawLen(row);
                for (1..cell_count + 1) |c| {
                    _ = l.rawGetIndex(row, @intCast(c));
                    const text = try w.valueText(&.{ .kind = .text });
                    if (w.cell_count == FrameBuffer.max_cells) return w.message.fail("the view shows more than {d} table cells", .{FrameBuffer.max_cells});
                    w.out.cells[w.cell_count] = .{ .row = @intCast(r), .column = @intCast(c), .text = text };
                    w.cell_count += 1;
                    l.pop(1);
                }
            }
            l.setTop(rows);
        }
        return w.out.cells[first..w.cell_count];
    }
};

/// Fill the compiled view at `compiled` with the values table at `values`
/// and write the Frame into `out`.
pub fn apply(l: Lua, compiled: c_int, values: c_int, out: *FrameBuffer, message: *Diagnostic) Error!*const Frame {
    const raw = l.testUserdata(compiled, metatable) orelse return message.fail("view must return a compiled view and its values: return my_view(values)", .{});
    const header: *const Header = @ptrCast(@alignCast(raw));
    const bytes: [*]const u8 = @ptrCast(raw);
    const nodes: [*]const Node = @ptrCast(@alignCast(bytes + @sizeOf(Header)));
    const pool = bytes + @sizeOf(Header) + header.count * @sizeOf(Node);
    const view: View = .{ .nodes = nodes[0..header.count], .pool = pool[0..header.pool_len] };

    const scope = l.absIndex(values);
    if (!l.checkStack(1)) return message.fail("Lua stack overflow", .{});
    _ = l.getUserValue(compiled, 1);
    defer l.pop(1);
    var w: Writer = .{ .out = out, .view = view, .l = l, .keys = l.getTop(), .message = message };
    if (view.nodes.len != 0) try w.emit(0, scope, 0, 0);

    var hash: std.hash.Wyhash = .init(0);
    for (out.items[0..w.count]) |*item| {
        hash.update(std.mem.asBytes(&item.kind));
        hash.update(std.mem.asBytes(&item.size));
        hash.update(std.mem.asBytes(&item.key));
        hash.update(std.mem.asBytes(&item.index));
        hash.update(std.mem.asBytes(&item.flag));
        hash.update(std.mem.asBytes(&item.choice));
        hash.update(std.mem.asBytes(&item.hint));
        for ([_][]const u8{ item.id, item.text, item.aux }) |text| {
            hash.update(std.mem.asBytes(&text.len));
            hash.update(text);
        }
        hash.update(std.mem.asBytes(&item.cells.len));
        for (item.cells) |*cell| {
            hash.update(std.mem.asBytes(&cell.row));
            hash.update(std.mem.asBytes(&cell.column));
            hash.update(std.mem.asBytes(&cell.text.len));
            hash.update(cell.text);
        }
    }
    out.frame = .{ .items = out.items[0..w.count], .hash = hash.final(), .serial = out.frame.serial };
    return &out.frame;
}

/// Push a userdata holding a copy of `view`, whose user value is the
/// table of slot names at `keys`.
pub fn push(view: View, l: Lua, keys: c_int) void {
    const nodes_size = view.nodes.len * @sizeOf(Node);
    const keys_at = l.absIndex(keys);
    const bytes = l.newUserdata(@sizeOf(Header) + nodes_size + view.pool.len, 1);
    const header: *Header = @ptrCast(bytes);
    header.* = .{ .count = @intCast(view.nodes.len), .pool_len = @intCast(view.pool.len) };
    @memcpy(bytes[@sizeOf(Header)..][0..nodes_size], std.mem.sliceAsBytes(view.nodes));
    @memcpy(bytes[@sizeOf(Header) + nodes_size ..][0..view.pool.len], view.pool);
    l.pushValue(keys_at);
    _ = l.setUserValue(-2, 1);
    _ = l.newMetatable(metatable);
    l.setMetatable(-2);
}

/// `value` with exactly `decimals` digits after the point, rounded half
/// away from zero. Values too large for the buffer show as "?".
///
/// The exact path rounds the shortest decimal form of `value`, so 1.005
/// shows as 1.01. Most values are instead scaled to an integer and
/// printed as one, several times faster: that rounds the same unless the
/// scaled value is about a half from an integer, where the exact path
/// decides.
fn formatFixed(buffer: []u8, value: f64, decimals: u8) []const u8 {
    const scaled = @abs(value) * std.math.pow(f64, 10, @floatFromInt(decimals));
    const near_half = @abs(scaled - @floor(scaled) - 0.5) <= @max(scaled, 1) * 0x1p-40;
    if (decimals > 15 or !(scaled < 0x1p52) or near_half)
        return std.fmt.bufPrint(buffer, "{d:.[1]}", .{ value, decimals }) catch "?";
    const units: u64 = @intFromFloat(@round(scaled));
    const unit = std.math.powi(u64, 10, decimals) catch unreachable;
    var writer: std.Io.Writer = .fixed(buffer);
    if (std.math.signbit(value)) writer.writeByte('-') catch return "?";
    writer.print("{d}", .{units / unit}) catch return "?";
    if (decimals != 0) writer.print(".{d:0>[1]}", .{ units % unit, decimals }) catch return "?";
    return writer.buffered();
}

const testing = std.testing;

test "View: formatFixed matches the exact formatting" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var fast: [64]u8 = undefined;
    var exact: [64]u8 = undefined;
    const special = [_]f64{ 0, -0.0, 0.5, -0.5, 1.005, 1.115, 2.675, -2.675, 0.285, 1e15, -1e-9, 123456789.125, 4503599627370495.5 };
    for (0..200_000) |i| {
        const decimals: u8 = @intCast(i % 9);
        const value = if (i < special.len * 9) special[i / 9] else switch (i % 3) {
            0 => (random.float(f64) - 0.5) * 2e6,
            1 => @as(f64, @floatFromInt(random.intRangeAtMost(i64, -1_000_000, 1_000_000))) / 1000 + 0.0005,
            else => (random.float(f64) - 0.5) * 1e-3,
        };
        try testing.expectEqualStrings(
            try std.fmt.bufPrint(&exact, "{d:.[1]}", .{ value, decimals }),
            formatFixed(&fast, value, decimals),
        );
    }
}

/// Pack the nodes that `code` returns, then push the packed view.
fn testView(code: [:0]const u8, b: *Builder, l: Lua, message: *Diagnostic) !void {
    if (!l.loadString(code) or !l.pcall(0, 1)) return error.LuaFailed;
    l.createTable(0, 0);
    const view = try pack(b, l, -2, -1, message);
    view.push(l, -1);
    l.replace(-3);
    l.pop(1);
}

test "View: pack reads the nodes, apply resolves values" {
    const gpa = testing.allocator;
    const l = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer l.close();
    l.openLibs();
    const b = try testing.allocator.create(Builder);
    defer testing.allocator.destroy(b);
    var message: Diagnostic = .{};
    try testView(
        \\return {
        \\  { kind = "column", size = 10 },
        \\  { kind = "text", size = 1, text = "Ticket" },
        \\  { kind = "number", size = 1, value = "mid", decimals = 2, prefix = "$" },
        \\  { kind = "when", size = 2, flag = "busy" },
        \\  { kind = "text", size = 1, value = "status" },
        \\  { kind = "each", size = 4, value = "orders" },
        \\  { kind = "row", size = 3 },
        \\  { kind = "text", size = 1, value = 1 },
        \\  { kind = "button", size = 1, id = "cancel", text = "x" },
        \\  { kind = "select", size = 1, id = "side", text = { "buy", "sell" }, value = "side" },
        \\}
    , b, l, &message);
    try testing.expectEqual(10, b.count);
    try testing.expectEqual(10, b.nodes[0].size);

    try testing.expect(l.loadString(
        \\return { mid = 101.456, busy = true, status = "sending", side = "sell",
        \\  orders = { { "A" }, { "B" } } }
    ) and l.pcall(0, 1));
    const out = try testing.allocator.create(FrameBuffer);
    defer testing.allocator.destroy(out);
    const frame = try apply(l, -2, -1, out, &message);
    // column, text, number, text(status), row, text, button, row, text, button, select
    try testing.expectEqual(11, frame.items.len);
    try testing.expectEqualStrings("$101.46", frame.items[2].text);
    try testing.expectEqualStrings("sending", frame.items[3].text);
    try testing.expectEqualStrings("B", frame.items[8].text);
    try testing.expectEqual(2, frame.items[9].index);
    try testing.expect(frame.items[6].key != frame.items[9].key);
    try testing.expectEqual(1, frame.items[10].choice);

    // The same values fill an equal Frame; another value changes it.
    const first = frame.hash;
    try testing.expectEqual(first, (try apply(l, -2, -1, out, &message)).hash);
    l.pushString("sent");
    l.setField(-2, "status");
    try testing.expect(first != (try apply(l, -2, -1, out, &message)).hash);
}

test "View: pack refuses nodes the kernel cannot read safely" {
    const gpa = testing.allocator;
    const l = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer l.close();
    const b = try testing.allocator.create(Builder);
    defer testing.allocator.destroy(b);
    const cases = [_][2][:0]const u8{
        .{ "return { { kind = 'column', size = 1 }, { kind = 'text', size = 1 } }", "node 1: size must count every node" },
        .{ "return { { kind = 'column', size = 3 }, { kind = 'row', size = 3 }, { kind = 'text', size = 1 } }", "node 2: size must count its subtree" },
        .{ "return { { kind = 'column', size = 4 }, { kind = 'row', size = 2 }, { kind = 'row', size = 2 }, { kind = 'text', size = 1 } }", "node 3 ends past its parent" },
        .{ "return { { kind = 'nope', size = 1 } }", "node 1 has no widget kind" },
        .{ "return { { kind = 'number', size = 1, decimals = 1.5 } }", "node 1: decimals must be an integer from 0 to 18" },
        .{ "return { { kind = 'text', size = 1, value = 0 } }", "node 1: value must be a slot name or a position from 1" },
    };
    for (cases) |case| {
        var message: Diagnostic = .{};
        l.setTop(0);
        testView(case[0], b, l, &message) catch {
            try testing.expectEqualStrings(case[1], message.text);
            continue;
        };
        return error.TestExpectedError;
    }
}

test "View: a table's cells take no widgets" {
    const gpa = testing.allocator;
    const l = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer l.close();
    l.openLibs();
    const b = try testing.allocator.create(Builder);
    defer testing.allocator.destroy(b);
    var message: Diagnostic = .{};
    try testView("return { { kind = 'table', size = 1, text = { 'a', 'b' }, value = 'rows' } }", b, l, &message);
    try testing.expect(l.loadString(
        \\local r = {} for i = 1, 5000 do r[i] = { i, i * 0.5 } end return { rows = r }
    ) and l.pcall(0, 1));
    const out = try testing.allocator.create(FrameBuffer);
    defer testing.allocator.destroy(out);
    const frame = try apply(l, -2, -1, out, &message);
    try testing.expectEqual(1, frame.items.len);
    try testing.expectEqual(10_000, frame.items[0].cells.len);
    try testing.expectEqual(5000, frame.items[0].cells[9_999].row);
    try testing.expectEqualStrings("2500", frame.items[0].cells[9_999].text);
}

test "View: apply takes only a compiled view" {
    const gpa = testing.allocator;
    const l = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer l.close();
    const out = try testing.allocator.create(FrameBuffer);
    defer testing.allocator.destroy(out);
    var message: Diagnostic = .{};
    l.createTable(0, 0);
    l.createTable(0, 0);
    try testing.expectError(error.Failed, apply(l, -2, -1, out, &message));
}
