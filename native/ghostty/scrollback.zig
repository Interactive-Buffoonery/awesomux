// MIT licensed, like awesoMux and Ghostty. Built inside the pinned Ghostty tree.
const std = @import("std");
const Screen = @import("Screen.zig");
const Page = @import("page.zig").Page;
const ScreenFormatter = @import("formatter.zig").ScreenFormatter;
const PageList = @import("PageList.zig");
const PageListFormatter = @import("formatter.zig").PageListFormatter;

pub const Limits = struct {
    rows: usize,
    cells: usize,
    page_bytes: usize,
};

pub const Error = error{TooLarge};

/// The caller must hold the renderer mutex for both admission and extraction.
/// Page metadata is available without decompressing history. Bound that work
/// too: a small number of cells can have unusually large grapheme storage.
pub fn read(screen: *Screen, limits: Limits, buffer: []u8) Error!usize {
    if (screen.pages.total_rows > limits.rows) return error.TooLarge;
    var cells_left = limits.cells;
    var bytes_left = limits.page_bytes;
    var rows_left = limits.rows;
    var node = screen.pages.pages.first;
    while (node) |n| : (node = n.next) {
        const rows: usize = n.rows();
        const cols: usize = n.cols();
        if (rows == 0 or cols == 0 or rows > rows_left) return error.TooLarge;
        rows_left -= rows;
        if (rows > cells_left / cols) return error.TooLarge;
        cells_left -= rows * cols;
        const page_bytes = Page.layout(n.capacity()).total_size;
        if (page_bytes > bytes_left) return error.TooLarge;
        bytes_left -= page_bytes;
    }

    // A fixed writer fails at the byte boundary; it never allocates a full
    // native string and never returns a partial history as a successful dump.
    var writer: std.Io.Writer = .fixed(buffer);
    const formatter: ScreenFormatter = .init(screen, .{
        .emit = .plain,
        .unwrap = true,
        .trim = false,
    });
    formatter.format(&writer) catch return error.TooLarge;
    return writer.end;
}

pub const Recent = struct {
    written: usize,
    older_output_omitted: bool,
};

/// The caller holds the renderer mutex. Admit a suffix using metadata only;
/// even a partial page is charged at its full decompressed backing size.
pub fn readRecent(screen: *Screen, limits: Limits, buffer: []u8) Error!Recent {
    const bottom = screen.pages.getBottomRight(.screen) orelse return error.TooLarge;
    var top: ?PageList.Pin = null;
    var rows_left = limits.rows;
    var cells_left = limits.cells;
    var bytes_left = limits.page_bytes;
    var selected_rows: usize = 0;
    var node = screen.pages.pages.last;
    while (node) |n| : (node = n.prev) {
        const rows: usize = n.rows();
        const cols: usize = n.cols();
        if (rows == 0 or cols == 0) break;
        const page_bytes = Page.layout(n.capacity()).total_size;
        if (page_bytes > bytes_left) break;
        const take = @min(rows, rows_left, cells_left / cols);
        if (take == 0) break;
        bytes_left -= page_bytes;
        rows_left -= take;
        cells_left -= take * cols;
        selected_rows += take;
        top = .{ .node = n, .y = @intCast(rows - take) };
        if (take < rows) break;
    }

    var start = top orelse return error.TooLarge;
    while (true) {
        var writer: std.Io.Writer = .fixed(buffer);
        // Direct pins avoid Selection's absolute-coordinate lookup through
        // all preceding history. No page before start is formatted/restored.
        var formatter: PageListFormatter = .init(&screen.pages, .{
            .emit = .plain,
            .unwrap = true,
            .trim = false,
        });
        formatter.top_left = start;
        formatter.bottom_right = bottom;
        formatter.format(&writer) catch {
            // Discard the failed prefix, including any partial UTF-8. Retry
            // fewer complete physical rows, always retaining the newest row.
            // A single oversized row fails rather than slicing a grapheme.
            if (selected_rows <= 1) return error.TooLarge;
            selected_rows /= 2;
            start = bottom.up(selected_rows - 1) orelse return error.TooLarge;
            start.x = 0;
            continue;
        };
        return .{
            .written = writer.end,
            .older_output_omitted = start.node.prev != null or start.y > 0,
        };
    }
}

pub const Viewport = struct {
    written: usize = 0,
    location: usize = 0,
    length: usize = 0,
};

const CellSpan = struct { start: usize, end: usize };

/// Caller holds the renderer mutex. Selection.order and pointFromPin(.screen)
/// walk history, and reading a user selection can format all of it. Instead,
/// locate both pins while emitting the viewport in display order. Never follow
/// a pin outside the viewport, even to decide which endpoint came first.
pub fn readViewport(screen: *Screen, buffer: []u8) Error!Viewport {
    if (screen.pages.rows > 8192) return error.TooLarge;
    var cells_left: usize = 262144;
    var page_bytes_left: usize = 16 * 1024 * 1024;
    var writer: std.Io.Writer = .fixed(buffer);
    var start: ?CellSpan = null;
    var end: ?CellSpan = null;
    const top = screen.pages.getTopLeft(.viewport);
    const bottom = screen.pages.getBottomRight(.viewport) orelse return error.TooLarge;
    var rows = top.rowIterator(.right_down, bottom);
    var previous_node: ?@FieldType(PageList.Pin, "node") = null;
    var newline = false;
    var written: usize = 0;
    while (rows.next()) |row| {
        if (row.node != previous_node) {
            const bytes = Page.layout(row.node.capacity()).total_size;
            if (bytes > page_bytes_left) return error.TooLarge;
            page_bytes_left -= bytes;
            previous_node = row.node;
        }
        const cols = row.node.cols();
        if (cols > cells_left) return error.TooLarge;
        cells_left -= cols;
        if (newline) writer.writeByte('\n') catch return error.TooLarge;
        newline = !row.rowAndCell().row.wrap;
        const cells = row.cells(.all);
        var count = cells.len;
        while (count > 0 and !cells[count - 1].hasText()) count -= 1;
        for (cells, 0..) |*cell, x| {
            if (cell.wide == .spacer_tail) continue;
            const before = writer.end;
            if (x < count and cell.wide != .spacer_head) {
                writer.printUnicodeCodepoint(if (cell.hasText()) cell.codepoint() else ' ') catch return error.TooLarge;
                if (cell.content_tag == .codepoint_grapheme) {
                    if (row.grapheme(cell)) |extra| {
                        for (extra) |cp| writer.printUnicodeCodepoint(cp) catch return error.TooLarge;
                    }
                }
                written = writer.end;
            }
            if (screen.selection) |sel| {
                const span: CellSpan = .{ .start = before, .end = writer.end };
                if (matchesCell(sel.start(), row, x, cell.gridWidth())) start = span;
                if (matchesCell(sel.end(), row, x, cell.gridWidth())) end = span;
            } else if (x >= count) break;
        }
    }

    // A partial or multi-row rectangular selection has no single faithful
    // range in the visible string. Leave both AX selection attributes empty.
    const result: Viewport = .{ .written = written };
    const sel = screen.selection orelse return result;
    const a = start orelse return result;
    const b = end orelse return result;
    if (sel.rectangle and (sel.start().node != sel.end().node or sel.start().y != sel.end().y)) return result;
    const lo = @min(a.start, b.start, written);
    const hi = @min(@max(a.end, b.end), written);
    if (lo == hi) return result;
    return .{
        .written = written,
        .location = std.unicode.calcUtf16LeLen(buffer[0..lo]) catch return error.TooLarge,
        .length = std.unicode.calcUtf16LeLen(buffer[lo..hi]) catch return error.TooLarge,
    };
}

fn matchesCell(pin: PageList.Pin, row: PageList.Pin, x: usize, width: usize) bool {
    return pin.node == row.node and pin.y == row.y and pin.x >= x and pin.x < x + width;
}

const testing = std.testing;
const test_limits: Limits = .{ .rows = 8192, .cells = 262144, .page_bytes = 16 * 1024 * 1024 };

test "awesomux-scrollback: stable small history matches the existing plain-text read" {
    var screen = try Screen.init(testing.io, testing.allocator, .{ .cols = 10, .rows = 3, .max_scrollback_bytes = 64 * 1024 * 1024 });
    defer screen.deinit();
    try screen.testWriteString("hello\nworld\u{0}\u{e9}");
    var buffer: [1024]u8 = undefined;
    const count = try read(&screen, test_limits, &buffer);
    const selection = @import("Selection.zig").init(screen.pages.getTopLeft(.screen), screen.pages.getBottomRight(.screen).?, false);
    const expected = try screen.selectionString(testing.allocator, .{ .sel = selection, .trim = false });
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, buffer[0..count]);
}

test "awesomux-scrollback: unchanged rendered rows cannot admit oversized live history" {
    var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24, .max_scrollback_bytes = 64 * 1024 * 1024 });
    defer terminal.deinit(testing.allocator);
    const cached_rows = terminal.screens.active.pages.total_rows;
    terminal.modes.set(.synchronized_output, true);
    for (0..4000) |_| try terminal.screens.active.testWriteString("ordinary ASCII output\n");
    try testing.expect(terminal.modes.get(.synchronized_output));
    try testing.expect(cached_rows * 80 < test_limits.cells);
    try testing.expect(terminal.screens.active.pages.total_rows * 80 > test_limits.cells);
    var buffer: [32]u8 = @splat(0xa5);
    try testing.expectError(error.TooLarge, read(terminal.screens.active, test_limits, &buffer));
    // Rejection happens before extraction touches even one output byte.
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0xa5)), &buffer);
}

test "awesomux-scrollback: exact byte capacity succeeds and one byte less rejects" {
    var screen = try Screen.init(testing.io, testing.allocator, .{ .cols = 10, .rows = 1, .max_scrollback_bytes = 0 });
    defer screen.deinit();
    try screen.testWriteString("1234567890");
    var buffer: [32]u8 = undefined;
    const count = try read(&screen, test_limits, &buffer);
    try testing.expect(count > 0);
    try testing.expectEqual(count, try read(&screen, test_limits, buffer[0..count]));
    try testing.expectError(error.TooLarge, read(&screen, test_limits, buffer[0 .. count - 1]));
}

test "awesomux-scrollback: grapheme bytes are bounded independently of cell count" {
    var screen = try Screen.init(testing.io, testing.allocator, .{ .cols = 10, .rows = 1, .max_scrollback_bytes = 0 });
    defer screen.deinit();
    try screen.testWriteString("a");
    for (0..100) |_| try screen.testWriteString("\u{0301}");
    var buffer: [32]u8 = undefined;
    try testing.expectError(error.TooLarge, read(&screen, test_limits, &buffer));
}

test "awesomux-scrollback: page memory and row limits reject before formatting" {
    var screen = try Screen.init(testing.io, testing.allocator, .{ .cols = 10, .rows = 3, .max_scrollback_bytes = 0 });
    defer screen.deinit();
    var buffer: [32]u8 = @splat(0xa5);
    var limits = test_limits;
    limits.page_bytes = 0;
    try testing.expectError(error.TooLarge, read(&screen, limits, &buffer));
    limits = test_limits;
    limits.rows = 2;
    try testing.expectError(error.TooLarge, read(&screen, limits, &buffer));
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0xa5)), &buffer);
}

test "awesomux-scrollback: compressed history is rejected without restoring its pages" {
    var screen = try Screen.init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24, .max_scrollback_bytes = 64 * 1024 * 1024 });
    defer screen.deinit();
    while (screen.pages.pages.first == screen.pages.getTopLeft(.active).node) {
        try screen.testWriteString("history\n");
    }
    if (screen.pages.compress(.full) == .unsupported) return error.SkipZigTest;
    const first = screen.pages.pages.first.?;
    try testing.expectEqual(.compressed, first.storage());
    var limits = test_limits;
    limits.page_bytes = 0;
    var buffer: [16384]u8 = undefined;
    try testing.expectError(error.TooLarge, read(&screen, limits, &buffer));
    try testing.expectEqual(.compressed, first.storage());
    _ = try read(&screen, test_limits, &buffer);
    try testing.expectEqual(.resident, first.storage());
}

test "awesomux-scrollback: AX reads only visible rows and maps selection to UTF-16 in history" {
    var screen = try Screen.init(testing.io, testing.allocator, .{ .cols = 80, .rows = 3, .max_scrollback_bytes = 64 * 1024 * 1024 });
    defer screen.deinit();
    for (0..4000) |_| try screen.testWriteString("old output\n");
    try screen.testWriteString("dup\n\u{1f680} dup e\u{301}\nlast\nnew");
    screen.scroll(.{ .delta_row = -1 });
    const top = screen.pages.getTopLeft(.viewport);
    const second = top.down(1).?;
    try screen.select(.init(second.right(7), second.right(3), false));
    const first = screen.pages.pages.first.?;
    const compressed = screen.pages.compress(.full) != .unsupported;
    if (compressed) try testing.expectEqual(.compressed, first.storage());

    var buffer: [128]u8 = undefined;
    const result = try readViewport(&screen, &buffer);
    try testing.expectEqualStrings("dup\n\u{1f680} dup e\u{301}\nlast", buffer[0..result.written]);
    try testing.expectEqual(7, result.location);
    try testing.expectEqual(6, result.length);
    try testing.expectError(error.TooLarge, readViewport(&screen, buffer[0..5]));

    try screen.select(.init(screen.pages.getTopLeft(.screen), second.right(3), false));
    const partial = try readViewport(&screen, &buffer);
    try testing.expectEqual(0, partial.length);
    if (compressed) try testing.expectEqual(.compressed, first.storage());
}
