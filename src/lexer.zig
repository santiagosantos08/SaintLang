const std = @import("std");
const span_mod = @import("span.zig");
const Span = span_mod.Span;
const Diagnostics = span_mod.Diagnostics;
const token_mod = @import("token.zig");
const Token = token_mod.Token;

pub const Lexer = struct {
    allocator: std.mem.Allocator,
    file_id: u32,
    source: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    col: u32 = 1,
    diags: *Diagnostics,

    pub fn init(allocator: std.mem.Allocator, file_id: u32, source: []const u8, diags: *Diagnostics) Lexer {
        return .{
            .allocator = allocator,
            .file_id = file_id,
            .source = source,
            .diags = diags,
        };
    }

    pub fn tokenize(self: *Lexer) ![]Token {
        var tokens: std.ArrayList(Token) = .empty;
        errdefer tokens.deinit(self.allocator);

        var last_kind: ?Token.Kind = null;

        while (true) {
            const saw_newline = self.skipWhitespaceAndComments();

            if (saw_newline) {
                if (last_kind) |lk| {
                    if (Token.triggersAsi(lk)) {
                        try tokens.append(self.allocator, .{
                            .kind = .semicolon,
                            .span = .{
                                .file_id = self.file_id,
                                .line = if (self.line > 1) self.line - 1 else 1,
                                .col = 1,
                                .len = 0,
                            },
                            .lexeme = ";",
                            .is_virtual = true,
                        });
                        last_kind = .semicolon;
                    }
                }
            }

            if (self.isAtEnd()) {
                if (last_kind) |lk| {
                    if (Token.triggersAsi(lk)) {
                        try tokens.append(self.allocator, .{
                            .kind = .semicolon,
                            .span = .{
                                .file_id = self.file_id,
                                .line = self.line,
                                .col = self.col,
                                .len = 0,
                            },
                            .lexeme = ";",
                            .is_virtual = true,
                        });
                    }
                }
                try tokens.append(self.allocator, .{
                    .kind = .eof,
                    .span = .{
                        .file_id = self.file_id,
                        .line = self.line,
                        .col = self.col,
                        .len = 0,
                    },
                    .lexeme = "",
                });
                break;
            }

            const tok = self.nextToken();
            last_kind = tok.kind;
            try tokens.append(self.allocator, tok);
        }

        return tokens.toOwnedSlice(self.allocator);
    }

    fn isAtEnd(self: *const Lexer) bool {
        return self.pos >= self.source.len;
    }

    fn peek(self: *const Lexer) u8 {
        if (self.isAtEnd()) return 0;
        return self.source[self.pos];
    }

    fn peekNext(self: *const Lexer) u8 {
        if (self.pos + 1 >= self.source.len) return 0;
        return self.source[self.pos + 1];
    }

    fn advance(self: *Lexer) u8 {
        const ch = self.source[self.pos];
        self.pos += 1;
        if (ch == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return ch;
    }

    fn skipWhitespaceAndComments(self: *Lexer) bool {
        var saw_newline = false;
        while (!self.isAtEnd()) {
            const c = self.peek();
            if (c == ' ' or c == '\t' or c == '\r') {
                _ = self.advance();
            } else if (c == '\n') {
                saw_newline = true;
                _ = self.advance();
            } else if (c == '/' and self.peekNext() == '/') {
                while (!self.isAtEnd() and self.peek() != '\n') {
                    _ = self.advance();
                }
            } else if (c == '/' and self.peekNext() == '*') {
                const start_line = self.line;
                const start_col = self.col;
                _ = self.advance(); // /
                _ = self.advance(); // *
                var depth: usize = 1;
                while (!self.isAtEnd() and depth > 0) {
                    if (self.peek() == '/' and self.peekNext() == '*') {
                        _ = self.advance();
                        _ = self.advance();
                        depth += 1;
                    } else if (self.peek() == '*' and self.peekNext() == '/') {
                        _ = self.advance();
                        _ = self.advance();
                        depth -= 1;
                    } else {
                        if (self.peek() == '\n') saw_newline = true;
                        _ = self.advance();
                    }
                }
                if (depth > 0) {
                    self.diags.reportError(.{
                        .file_id = self.file_id,
                        .line = start_line,
                        .col = start_col,
                        .len = 2,
                    }, "unterminated block comment", .{});
                }
            } else {
                break;
            }
        }
        return saw_newline;
    }

    fn nextToken(self: *Lexer) Token {
        const start_pos = self.pos;
        const start_line = self.line;
        const start_col = self.col;
        const c = self.advance();

        if (isIdentStart(c)) {
            while (!self.isAtEnd() and isIdentContinue(self.peek())) {
                _ = self.advance();
            }
            const lexeme = self.source[start_pos..self.pos];
            const kind = token_mod.keywords.get(lexeme) orelse .ident;
            return self.makeToken(kind, start_pos, start_line, start_col);
        }

        if (std.ascii.isDigit(c)) {
            return self.lexNumber(start_pos, start_line, start_col);
        }

        if (c == '"') {
            return self.lexString(start_pos, start_line, start_col);
        }

        if (c == '\'') {
            return self.lexChar(start_pos, start_line, start_col);
        }

        return switch (c) {
            '(' => self.makeToken(.lparen, start_pos, start_line, start_col),
            ')' => self.makeToken(.rparen, start_pos, start_line, start_col),
            '{' => self.makeToken(.lbrace, start_pos, start_line, start_col),
            '}' => self.makeToken(.rbrace, start_pos, start_line, start_col),
            '[' => self.makeToken(.lbracket, start_pos, start_line, start_col),
            ']' => self.makeToken(.rbracket, start_pos, start_line, start_col),
            ',' => self.makeToken(.comma, start_pos, start_line, start_col),
            '.' => blk: {
                if (self.peek() == '.') {
                    _ = self.advance();
                    break :blk self.makeToken(.dot_dot, start_pos, start_line, start_col);
                }
                break :blk self.makeToken(.dot, start_pos, start_line, start_col);
            },
            ';' => self.makeToken(.semicolon, start_pos, start_line, start_col),
            '?' => self.makeToken(.question, start_pos, start_line, start_col),
            '@' => self.makeToken(.at, start_pos, start_line, start_col),
            '%' => self.makeToken(.percent, start_pos, start_line, start_col),
            ':' => blk: {
                if (self.peek() == ':') {
                    _ = self.advance();
                    break :blk self.makeToken(.colon_colon, start_pos, start_line, start_col);
                }
                break :blk self.makeToken(.colon, start_pos, start_line, start_col);
            },
            '+' => blk: {
                if (self.peek() == '=') {
                    _ = self.advance();
                    break :blk self.makeToken(.plus_eq, start_pos, start_line, start_col);
                }
                break :blk self.makeToken(.plus, start_pos, start_line, start_col);
            },
            '-' => blk: {
                if (self.peek() == '>') {
                    _ = self.advance();
                    break :blk self.makeToken(.arrow, start_pos, start_line, start_col);
                }
                if (self.peek() == '=') {
                    _ = self.advance();
                    break :blk self.makeToken(.minus_eq, start_pos, start_line, start_col);
                }
                break :blk self.makeToken(.minus, start_pos, start_line, start_col);
            },
            '*' => blk: {
                if (self.peek() == '=') {
                    _ = self.advance();
                    break :blk self.makeToken(.star_eq, start_pos, start_line, start_col);
                }
                break :blk self.makeToken(.star, start_pos, start_line, start_col);
            },
            '/' => blk: {
                if (self.peek() == '=') {
                    _ = self.advance();
                    break :blk self.makeToken(.slash_eq, start_pos, start_line, start_col);
                }
                break :blk self.makeToken(.slash, start_pos, start_line, start_col);
            },
            '=' => blk: {
                if (self.peek() == '=') {
                    _ = self.advance();
                    break :blk self.makeToken(.eq_eq, start_pos, start_line, start_col);
                }
                if (self.peek() == '>') {
                    _ = self.advance();
                    break :blk self.makeToken(.fat_arrow, start_pos, start_line, start_col);
                }
                break :blk self.makeToken(.eq, start_pos, start_line, start_col);
            },
            '!' => blk: {
                if (self.peek() == '=') {
                    _ = self.advance();
                    break :blk self.makeToken(.bang_eq, start_pos, start_line, start_col);
                }
                break :blk self.makeToken(.bang, start_pos, start_line, start_col);
            },
            '<' => blk: {
                if (self.peek() == '=') {
                    _ = self.advance();
                    break :blk self.makeToken(.lt_eq, start_pos, start_line, start_col);
                }
                break :blk self.makeToken(.lt, start_pos, start_line, start_col);
            },
            '>' => blk: {
                if (self.peek() == '=') {
                    _ = self.advance();
                    break :blk self.makeToken(.gt_eq, start_pos, start_line, start_col);
                }
                break :blk self.makeToken(.gt, start_pos, start_line, start_col);
            },
            '&' => blk: {
                if (self.peek() == '&') {
                    _ = self.advance();
                    break :blk self.makeToken(.amp_amp, start_pos, start_line, start_col);
                }
                self.diags.reportError(.{
                    .file_id = self.file_id,
                    .line = start_line,
                    .col = start_col,
                    .len = 1,
                }, "unexpected character '&' (did you mean '&&'?)", .{});
                break :blk self.makeToken(.invalid, start_pos, start_line, start_col);
            },
            '|' => blk: {
                if (self.peek() == '|') {
                    _ = self.advance();
                    break :blk self.makeToken(.pipe_pipe, start_pos, start_line, start_col);
                }
                self.diags.reportError(.{
                    .file_id = self.file_id,
                    .line = start_line,
                    .col = start_col,
                    .len = 1,
                }, "unexpected character '|' (did you mean '||'?)", .{});
                break :blk self.makeToken(.invalid, start_pos, start_line, start_col);
            },
            else => {
                self.diags.reportError(.{
                    .file_id = self.file_id,
                    .line = start_line,
                    .col = start_col,
                    .len = 1,
                }, "unexpected character '{c}'", .{c});
                return self.makeToken(.invalid, start_pos, start_line, start_col);
            },
        };
    }

    fn lexNumber(self: *Lexer, start_pos: usize, start_line: u32, start_col: u32) Token {
        var is_float = false;
        while (!self.isAtEnd() and (std.ascii.isDigit(self.peek()) or self.peek() == '_')) {
            _ = self.advance();
        }
        if (self.peek() == '.' and std.ascii.isDigit(self.peekNext())) {
            is_float = true;
            _ = self.advance(); // .
            while (!self.isAtEnd() and (std.ascii.isDigit(self.peek()) or self.peek() == '_')) {
                _ = self.advance();
            }
        }
        return self.makeToken(if (is_float) .float_lit else .int_lit, start_pos, start_line, start_col);
    }

    fn lexString(self: *Lexer, start_pos: usize, start_line: u32, start_col: u32) Token {
        while (!self.isAtEnd() and self.peek() != '"') {
            if (self.peek() == '\\') {
                _ = self.advance();
                if (!self.isAtEnd()) _ = self.advance();
            } else if (self.peek() == '\n') {
                self.diags.reportError(.{
                    .file_id = self.file_id,
                    .line = start_line,
                    .col = start_col,
                    .len = 1,
                }, "unterminated string literal", .{});
                return self.makeToken(.invalid, start_pos, start_line, start_col);
            } else {
                _ = self.advance();
            }
        }
        if (self.isAtEnd()) {
            self.diags.reportError(.{
                .file_id = self.file_id,
                .line = start_line,
                .col = start_col,
                .len = 1,
            }, "unterminated string literal", .{});
            return self.makeToken(.invalid, start_pos, start_line, start_col);
        }
        _ = self.advance(); // closing "
        return self.makeToken(.string_lit, start_pos, start_line, start_col);
    }

    fn lexChar(self: *Lexer, start_pos: usize, start_line: u32, start_col: u32) Token {
        if (!self.isAtEnd() and self.peek() == '\\') {
            _ = self.advance();
            if (!self.isAtEnd()) _ = self.advance();
        } else if (!self.isAtEnd() and self.peek() != '\'') {
            _ = self.advance();
        }
        if (self.isAtEnd() or self.peek() != '\'') {
            self.diags.reportError(.{
                .file_id = self.file_id,
                .line = start_line,
                .col = start_col,
                .len = 1,
            }, "unterminated character literal", .{});
            return self.makeToken(.invalid, start_pos, start_line, start_col);
        }
        _ = self.advance(); // closing '
        return self.makeToken(.char_lit, start_pos, start_line, start_col);
    }

    fn makeToken(self: *const Lexer, kind: Token.Kind, start_pos: usize, start_line: u32, start_col: u32) Token {
        const lexeme = self.source[start_pos..self.pos];
        return .{
            .kind = kind,
            .span = .{
                .file_id = self.file_id,
                .line = start_line,
                .col = start_col,
                .len = @intCast(lexeme.len),
            },
            .lexeme = lexeme,
        };
    }

    fn isIdentStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_';
    }

    fn isIdentContinue(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }
};

test "lexer ASI and nested comments" {
    const gpa = std.testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();

    const src =
        \\// line comment
        \\/* outer /* inner */ still outer */
        \\let x = 10_000
        \\view
    ;
    const fid = try diags.addFile("test.st", src);
    var lexer = Lexer.init(gpa, fid, src, &diags);
    const toks = try lexer.tokenize();
    defer gpa.free(toks);

    try std.testing.expect(!diags.hasErrors());
    try std.testing.expectEqual(Token.Kind.kw_let, toks[0].kind);
    try std.testing.expectEqual(Token.Kind.ident, toks[1].kind);
    try std.testing.expectEqual(Token.Kind.eq, toks[2].kind);
    try std.testing.expectEqual(Token.Kind.int_lit, toks[3].kind);
    try std.testing.expectEqual(Token.Kind.semicolon, toks[4].kind);
    try std.testing.expect(toks[4].is_virtual);
    try std.testing.expectEqual(Token.Kind.kw_view, toks[5].kind);
    try std.testing.expect(Token.isReservedFuture(toks[5].kind));
}
