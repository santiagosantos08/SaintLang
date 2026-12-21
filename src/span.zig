const std = @import("std");

/// Source span carried by every token and AST node for diagnostics and debug info.
pub const Span = struct {
    file_id: u32 = 0,
    line: u32 = 1,
    col: u32 = 1,
    len: u32 = 0,

    pub fn merge(a: Span, b: Span) Span {
        if (a.file_id != b.file_id) return a;
        if (a.line == b.line) {
            const end_col = @max(a.col + a.len, b.col + b.len);
            const start_col = @min(a.col, b.col);
            return .{
                .file_id = a.file_id,
                .line = a.line,
                .col = start_col,
                .len = end_col - start_col,
            };
        }
        return if (a.line < b.line) a else b;
    }
};

pub const SourceFile = struct {
    id: u32,
    path: []const u8,
    content: []const u8,
};

pub const Severity = enum {
    err,
    warning,
    note,
};

pub const Diagnostic = struct {
    severity: Severity,
    span: Span,
    message: []const u8,
};

pub const Diagnostics = struct {
    allocator: std.mem.Allocator,
    files: std.ArrayList(SourceFile) = .empty,
    items: std.ArrayList(Diagnostic) = .empty,
    error_count: usize = 0,
    warning_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Diagnostics {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Diagnostics) void {
        for (self.items.items) |d| {
            self.allocator.free(d.message);
        }
        self.items.deinit(self.allocator);
        self.files.deinit(self.allocator);
    }

    pub fn addFile(self: *Diagnostics, path: []const u8, content: []const u8) !u32 {
        const id: u32 = @intCast(self.files.items.len);
        try self.files.append(self.allocator, .{
            .id = id,
            .path = path,
            .content = content,
        });
        return id;
    }

    pub fn reportError(self: *Diagnostics, span: Span, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        self.items.append(self.allocator, .{
            .severity = .err,
            .span = span,
            .message = msg,
        }) catch {
            self.allocator.free(msg);
            return;
        };
        self.error_count += 1;
    }

    pub fn reportWarning(self: *Diagnostics, span: Span, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        self.items.append(self.allocator, .{
            .severity = .warning,
            .span = span,
            .message = msg,
        }) catch {
            self.allocator.free(msg);
            return;
        };
        self.warning_count += 1;
    }

    pub fn hasErrors(self: *const Diagnostics) bool {
        return self.error_count > 0;
    }

    pub fn printAll(self: *const Diagnostics) void {
        for (self.items.items) |d| {
            const label = switch (d.severity) {
                .err => "error",
                .warning => "warning",
                .note => "note",
            };
            const file_path = if (d.span.file_id < self.files.items.len)
                self.files.items[d.span.file_id].path
            else
                "<unknown>";

            std.debug.print("{s}:{d}:{d}: {s}: {s}\n", .{
                file_path,
                d.span.line,
                d.span.col,
                label,
                d.message,
            });

            if (d.span.file_id < self.files.items.len) {
                const content = self.files.items[d.span.file_id].content;
                if (getLine(content, d.span.line)) |line_text| {
                    std.debug.print("  {d} | {s}\n", .{ d.span.line, line_text });
                    std.debug.print("    | ", .{});
                    var c: u32 = 1;
                    while (c < d.span.col) : (c += 1) {
                        std.debug.print(" ", .{});
                    }
                    const caret_len = @max(@as(u32, 1), d.span.len);
                    var k: u32 = 0;
                    while (k < caret_len) : (k += 1) {
                        std.debug.print("{s}", .{if (k == 0) "^" else "~"});
                    }
                    std.debug.print("\n", .{});
                }
            }
        }
    }

    fn getLine(content: []const u8, target_line: u32) ?[]const u8 {
        if (target_line == 0) return null;
        var current: u32 = 1;
        var start: usize = 0;
        var i: usize = 0;
        while (i <= content.len) : (i += 1) {
            if (i == content.len or content[i] == '\n') {
                if (current == target_line) {
                    var end = i;
                    if (end > start and content[end - 1] == '\r') end -= 1;
                    return content[start..end];
                }
                current += 1;
                start = i + 1;
            }
        }
        return null;
    }
};
