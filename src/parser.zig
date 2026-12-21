const std = @import("std");
const span_mod = @import("span.zig");
const Span = span_mod.Span;
const Diagnostics = span_mod.Diagnostics;
const Token = @import("token.zig").Token;
const ast = @import("ast.zig");

pub const ParseError = error{
    UnexpectedToken,
    OutOfMemory,
};

pub const Parser = struct {
    arena: std.mem.Allocator,
    tokens: []const Token,
    pos: usize = 0,
    diags: *Diagnostics,

    pub fn init(arena: std.mem.Allocator, tokens: []const Token, diags: *Diagnostics) Parser {
        return .{
            .arena = arena,
            .tokens = tokens,
            .diags = diags,
        };
    }

    pub fn parseProgram(self: *Parser) !ast.Program {
        var imports: std.ArrayList(ast.ImportDecl) = .empty;
        var decls: std.ArrayList(ast.TopDecl) = .empty;
        const start_span = self.peek().span;

        while (!self.isAtEnd()) {
            self.skipSemicolons();
            if (self.isAtEnd()) break;

            const tok = self.peek();
            if (Token.isReservedFuture(tok.kind)) {
                self.diags.reportError(tok.span, "keyword '{s}' is reserved for a future milestone of SaintLang", .{tok.lexeme});
                _ = self.advance();
                self.synchronizeTopLevel();
                continue;
            }

            if (tok.kind == .kw_import) {
                if (self.parseImportDecl()) |imp| {
                    try imports.append(self.arena, imp);
                } else |_| {
                    self.synchronizeTopLevel();
                }
            } else {
                if (self.parseTopDecl()) |decl| {
                    try decls.append(self.arena, decl);
                } else |_| {
                    self.synchronizeTopLevel();
                }
            }
        }

        return .{
            .imports = try imports.toOwnedSlice(self.arena),
            .decls = try decls.toOwnedSlice(self.arena),
            .span = start_span,
        };
    }

    fn parseImportDecl(self: *Parser) ParseError!ast.ImportDecl {
        const kw = try self.expect(.kw_import, "expected 'import'");
        const path = try self.parsePath();
        const end_span = self.previous().span;
        self.skipSemicolons();
        return .{
            .path = path,
            .span = Span.merge(kw.span, end_span),
        };
    }

    fn parseAttribute(self: *Parser) ParseError!ast.Attribute {
        const at_tok = try self.expect(.at, "expected '@'");
        const name_tok = try self.expect(.ident, "expected attribute name after '@'");
        var args: std.ArrayList(ast.AttrArg) = .empty;
        if (self.match(.lparen)) {
            while (!self.isAtEnd() and self.peek().kind != .rparen) {
                self.skipSemicolons();
                if (self.peek().kind == .rparen) break;
                const astart = self.peek().span;
                const key_tok = try self.expect(.ident, "expected attribute argument name");
                if (self.match(.colon)) {
                    const vtok = self.peek();
                    const val: ast.AttrArg.Value = switch (vtok.kind) {
                        .string_lit => blk: {
                            _ = self.advance();
                            break :blk .{ .string_lit = try unescapeString(self.arena, vtok.lexeme) };
                        },
                        .char_lit => blk: {
                            _ = self.advance();
                            break :blk .{ .char_lit = parseCharLit(vtok.lexeme) };
                        },
                        .int_lit => blk: {
                            _ = self.advance();
                            break :blk .{ .int_lit = parseIntLit(vtok.lexeme) catch 0 };
                        },
                        .kw_true, .kw_false => blk: {
                            _ = self.advance();
                            break :blk .{ .bool_lit = vtok.kind == .kw_true };
                        },
                        else => {
                            self.diags.reportError(vtok.span, "expected literal value in attribute argument", .{});
                            return error.UnexpectedToken;
                        },
                    };
                    try args.append(self.arena, .{ .name = key_tok.lexeme, .value = val, .span = Span.merge(astart, vtok.span) });
                } else {
                    try args.append(self.arena, .{ .name = null, .value = .{ .flag = key_tok.lexeme }, .span = key_tok.span });
                }
                if (!self.match(.comma)) break;
            }
            _ = try self.expect(.rparen, "expected ')' after attribute arguments");
        }
        return .{
            .name = name_tok.lexeme,
            .args = try args.toOwnedSlice(self.arena),
            .span = Span.merge(at_tok.span, self.previous().span),
        };
    }

    fn parseTopDecl(self: *Parser) ParseError!ast.TopDecl {
        const start = self.peek().span;
        var attr: ?[]const u8 = null;
        var attr_full: ?ast.Attribute = null;
        if (self.peek().kind == .at) {
            const parsed_attr = try self.parseAttribute();
            attr = parsed_attr.name;
            attr_full = parsed_attr;
            self.skipSemicolons();
        }
        var is_pub = false;
        if (self.match(.kw_pub)) {
            is_pub = true;
        }

        const tok = self.peek();
        if (Token.isReservedFuture(tok.kind)) {
            self.diags.reportError(tok.span, "keyword '{s}' is reserved for a future milestone of SaintLang", .{tok.lexeme});
            return error.UnexpectedToken;
        }

        return switch (tok.kind) {
            .kw_fn => blk: {
                const f = try self.parseFnDecl();
                break :blk .{ .is_pub = is_pub, .attr = attr, .attr_full = attr_full, .kind = .{ .fn_decl = f }, .span = Span.merge(start, f.span) };
            },
            .kw_struct => blk: {
                const s = try self.parseStructDecl();
                break :blk .{ .is_pub = is_pub, .attr = attr, .attr_full = attr_full, .kind = .{ .struct_decl = s }, .span = Span.merge(start, s.span) };
            },
            .kw_enum => blk: {
                const e = try self.parseEnumDecl();
                break :blk .{ .is_pub = is_pub, .attr = attr, .attr_full = attr_full, .kind = .{ .enum_decl = e }, .span = Span.merge(start, e.span) };
            },
            .kw_machine => blk: {
                const m = try self.parseMachineDecl();
                break :blk .{ .is_pub = is_pub, .attr = attr, .attr_full = attr_full, .kind = .{ .machine_decl = m }, .span = Span.merge(start, m.span) };
            },
            .kw_extern => blk: {
                const ex = try self.parseExternBlock();
                break :blk .{ .is_pub = is_pub, .attr = attr, .attr_full = attr_full, .kind = .{ .extern_block = ex }, .span = Span.merge(start, ex.span) };
            },
            .kw_comptime => blk: {
                _ = self.advance();
                _ = try self.expect(.kw_assert, "expected 'assert' after 'comptime'");
                _ = try self.expect(.lparen, "expected '(' after 'comptime assert'");
                const cond = try self.parseExpr(true);
                const close = try self.expect(.rparen, "expected ')' after comptime assert condition");
                break :blk .{ .is_pub = is_pub, .attr = attr, .attr_full = attr_full, .kind = .{ .comptime_assert = cond }, .span = Span.merge(start, close.span) };
            },
            else => {
                self.diags.reportError(tok.span, "expected top-level declaration ('fn', 'struct', 'enum', 'machine', 'extern', 'comptime', or 'import'), found '{s}'", .{tok.lexeme});
                return error.UnexpectedToken;
            },
        };
    }

    fn parseExternBlock(self: *Parser) ParseError!ast.ExternBlock {
        const kw = try self.expect(.kw_extern, "expected 'extern'");
        const abi_tok = try self.expect(.string_lit, "expected ABI string literal (e.g. \"C\") after 'extern'");
        const abi = try unescapeString(self.arena, abi_tok.lexeme);

        var library: ?[]const u8 = null;
        if (self.peek().kind == .ident and std.mem.eql(u8, self.peek().lexeme, "library")) {
            _ = self.advance();
            _ = try self.expect(.lparen, "expected '(' after 'library'");
            const lib_tok = try self.expect(.string_lit, "expected library name string literal");
            library = try unescapeString(self.arena, lib_tok.lexeme);
            _ = try self.expect(.rparen, "expected ')' after library name");
        }

        _ = try self.expect(.lbrace, "expected '{' to open extern block");
        var fns: std.ArrayList(ast.ExternFnDecl) = .empty;
        while (!self.isAtEnd() and self.peek().kind != .rbrace) {
            self.skipSemicolons();
            if (self.peek().kind == .rbrace) break;
            const fn_kw = try self.expect(.kw_fn, "expected 'fn' inside extern block");
            const name_tok = try self.expect(.ident, "expected extern function name");
            _ = try self.expect(.lparen, "expected '(' after extern function name");
            var params: std.ArrayList(ast.Param) = .empty;
            if (self.peek().kind != .rparen) {
                while (true) {
                    self.skipSemicolons();
                    if (self.peek().kind == .rparen) break;
                    const p = try self.parseParam();
                    try params.append(self.arena, p);
                    if (!self.match(.comma)) break;
                }
            }
            _ = try self.expect(.rparen, "expected ')' after extern function params");
            var ret_ty: ?*ast.TypeExpr = null;
            if (self.match(.arrow)) {
                ret_ty = try self.parseTypeExpr();
            }
            try fns.append(self.arena, .{
                .name = name_tok.lexeme,
                .params = try params.toOwnedSlice(self.arena),
                .return_type = ret_ty,
                .span = Span.merge(fn_kw.span, self.previous().span),
            });
            self.skipSemicolons();
        }
        const close = try self.expect(.rbrace, "expected '}' to close extern block");
        return .{
            .abi = abi,
            .library = library,
            .fns = try fns.toOwnedSlice(self.arena),
            .span = Span.merge(kw.span, close.span),
        };
    }

    fn parseStructDecl(self: *Parser) ParseError!ast.StructDecl {
        const kw = try self.expect(.kw_struct, "expected 'struct'");
        const name_tok = try self.expect(.ident, "expected struct name");
        const generic_params = try self.parseOptionalGenericParams();
        _ = try self.expect(.lbrace, "expected '{' after struct name");

        var fields: std.ArrayList(ast.FieldDecl) = .empty;
        while (!self.isAtEnd() and self.peek().kind != .rbrace) {
            self.skipSemicolons();
            if (self.peek().kind == .rbrace) break;
            const field = try self.parseFieldDecl();
            try fields.append(self.arena, field);
            _ = self.match(.comma);
            self.skipSemicolons();
        }
        const close = try self.expect(.rbrace, "expected '}' to close struct declaration");
        return .{
            .name = name_tok.lexeme,
            .generic_params = generic_params,
            .fields = try fields.toOwnedSlice(self.arena),
            .span = Span.merge(kw.span, close.span),
        };
    }

    fn parseFieldDecl(self: *Parser) ParseError!ast.FieldDecl {
        const start = self.peek().span;
        var attr: ?ast.Attribute = null;
        if (self.peek().kind == .at) {
            attr = try self.parseAttribute();
            self.skipSemicolons();
        }
        const name_tok = try self.expect(.ident, "expected field name");
        _ = try self.expect(.colon, "expected ':' after field name");
        const ty = try self.parseTypeExpr();
        var default_val: ?*ast.Expr = null;
        if (self.match(.eq)) {
            default_val = try self.parseExpr(true);
        }
        return .{
            .attr = attr,
            .name = name_tok.lexeme,
            .type_expr = ty,
            .default_value = default_val,
            .span = Span.merge(start, self.previous().span),
        };
    }

    fn parseEnumDecl(self: *Parser) ParseError!ast.EnumDecl {
        const kw = try self.expect(.kw_enum, "expected 'enum'");
        const name_tok = try self.expect(.ident, "expected enum name");
        const generic_params = try self.parseOptionalGenericParams();
        _ = try self.expect(.lbrace, "expected '{' after enum name");

        var variants: std.ArrayList(ast.VariantDecl) = .empty;
        while (!self.isAtEnd() and self.peek().kind != .rbrace) {
            self.skipSemicolons();
            if (self.peek().kind == .rbrace) break;
            const variant = try self.parseVariantDecl();
            try variants.append(self.arena, variant);
            _ = self.match(.comma);
            self.skipSemicolons();
        }
        const close = try self.expect(.rbrace, "expected '}' to close enum declaration");
        return .{
            .name = name_tok.lexeme,
            .generic_params = generic_params,
            .variants = try variants.toOwnedSlice(self.arena),
            .span = Span.merge(kw.span, close.span),
        };
    }

    fn parseMachineDecl(self: *Parser) ParseError!ast.MachineDecl {
        const kw = try self.expect(.kw_machine, "expected 'machine'");
        const name_tok = try self.expect(.ident, "expected machine name");
        _ = try self.expect(.lbrace, "expected '{' after machine name");

        var states: std.ArrayList(ast.VariantDecl) = .empty;
        var transitions: std.ArrayList(ast.MachineTransition) = .empty;

        while (!self.isAtEnd() and self.peek().kind != .rbrace) {
            self.skipSemicolons();
            if (self.peek().kind == .rbrace) break;

            if (self.match(.kw_transitions)) {
                _ = try self.expect(.lbrace, "expected '{' after 'transitions'");
                while (!self.isAtEnd() and self.peek().kind != .rbrace) {
                    self.skipSemicolons();
                    if (self.peek().kind == .rbrace) break;
                    const from_tok = try self.expect(.ident, "expected source state name in transition");
                    _ = try self.expect(.arrow, "expected '->' in transition rule");
                    const to_tok = try self.expect(.ident, "expected target state name in transition");
                    try transitions.append(self.arena, .{
                        .from_state = from_tok.lexeme,
                        .to_state = to_tok.lexeme,
                        .span = Span.merge(from_tok.span, to_tok.span),
                    });
                    _ = self.match(.comma);
                    self.skipSemicolons();
                }
                _ = try self.expect(.rbrace, "expected '}' to close transitions block");
            } else {
                const st = try self.parseVariantDecl();
                try states.append(self.arena, st);
            }
            _ = self.match(.comma);
            self.skipSemicolons();
        }

        const close = try self.expect(.rbrace, "expected '}' to close machine declaration");
        return .{
            .name = name_tok.lexeme,
            .states = try states.toOwnedSlice(self.arena),
            .transitions = try transitions.toOwnedSlice(self.arena),
            .span = Span.merge(kw.span, close.span),
        };
    }

    fn parseVariantDecl(self: *Parser) ParseError!ast.VariantDecl {
        const start = self.peek().span;
        var attr: ?[]const u8 = null;
        if (self.match(.at)) {
            const attr_tok = try self.expect(.ident, "expected attribute name after '@'");
            attr = attr_tok.lexeme;
            self.skipSemicolons();
        }
        const name_tok = try self.expect(.ident, "expected enum variant name");

        var payload: ast.VariantDecl.Payload = .unit;
        if (self.match(.lparen)) {
            var types: std.ArrayList(*ast.TypeExpr) = .empty;
            if (self.peek().kind != .rparen) {
                while (true) {
                    const t = try self.parseTypeExpr();
                    try types.append(self.arena, t);
                    if (!self.match(.comma)) break;
                    if (self.peek().kind == .rparen) break;
                }
            }
            _ = try self.expect(.rparen, "expected ')' after variant tuple types");
            payload = .{ .tuple = try types.toOwnedSlice(self.arena) };
        } else if (self.match(.lbrace)) {
            var fields: std.ArrayList(ast.FieldDecl) = .empty;
            while (!self.isAtEnd() and self.peek().kind != .rbrace) {
                self.skipSemicolons();
                if (self.peek().kind == .rbrace) break;
                const f = try self.parseFieldDecl();
                try fields.append(self.arena, f);
                _ = self.match(.comma);
                self.skipSemicolons();
            }
            _ = try self.expect(.rbrace, "expected '}' after variant struct fields");
            payload = .{ .struct_fields = try fields.toOwnedSlice(self.arena) };
        }

        return .{
            .attr = attr,
            .name = name_tok.lexeme,
            .payload = payload,
            .span = Span.merge(start, self.previous().span),
        };
    }

    fn parseFnDecl(self: *Parser) ParseError!ast.FnDecl {
        const kw = try self.expect(.kw_fn, "expected 'fn'");
        const name_tok = try self.expect(.ident, "expected function name");
        const generic_params = try self.parseOptionalGenericParams();
        _ = try self.expect(.lparen, "expected '(' after function name");

        var params: std.ArrayList(ast.Param) = .empty;
        if (self.peek().kind != .rparen) {
            while (true) {
                self.skipSemicolons();
                if (self.peek().kind == .rparen) break;
                const param = try self.parseParam();
                try params.append(self.arena, param);
                if (!self.match(.comma)) break;
            }
        }
        _ = try self.expect(.rparen, "expected ')' after function parameters");

        var ret_ty: ?*ast.TypeExpr = null;
        if (self.match(.arrow)) {
            ret_ty = try self.parseTypeExpr();
        }

        self.skipSemicolons();
        var reqs: std.ArrayList(*ast.Expr) = .empty;
        while (self.match(.kw_requires)) {
            _ = try self.expect(.lparen, "expected '(' after 'requires'");
            const cond = try self.parseExpr(true);
            _ = try self.expect(.rparen, "expected ')' after requires condition");
            try reqs.append(self.arena, cond);
            self.skipSemicolons();
        }

        const body = try self.parseBlock();
        return .{
            .name = name_tok.lexeme,
            .generic_params = generic_params,
            .params = try params.toOwnedSlice(self.arena),
            .return_type = ret_ty,
            .requires_clauses = try reqs.toOwnedSlice(self.arena),
            .body = body,
            .span = Span.merge(kw.span, body.span),
        };
    }

    fn parseParam(self: *Parser) ParseError!ast.Param {
        const start = self.peek().span;
        var mode: ast.ParamMode = .let;
        if (self.match(.kw_let)) {
            mode = .let;
        } else if (self.match(.kw_inout)) {
            mode = .inout;
        } else if (self.match(.kw_move)) {
            mode = .move;
        }
        const name_tok = try self.expect(.ident, "expected parameter name");
        _ = try self.expect(.colon, "expected ':' after parameter name");
        const ty = try self.parseTypeExpr();
        return .{
            .mode = mode,
            .name = name_tok.lexeme,
            .type_expr = ty,
            .span = Span.merge(start, ty.span),
        };
    }

    fn parseOptionalGenericParams(self: *Parser) ParseError![]const []const u8 {
        if (!self.match(.lt)) return &.{};
        var params: std.ArrayList([]const u8) = .empty;
        while (true) {
            const ident = try self.expect(.ident, "expected generic type parameter name");
            try params.append(self.arena, ident.lexeme);
            if (!self.match(.comma)) break;
        }
        _ = try self.expect(.gt, "expected '>' after generic parameters");
        return params.toOwnedSlice(self.arena);
    }

    fn parseTypeExpr(self: *Parser) ParseError!*ast.TypeExpr {
        const start = self.peek().span;
        const path = try self.parsePath();
        var type_args: std.ArrayList(ast.TypeArg) = .empty;

        if (self.match(.lt)) {
            while (true) {
                if (self.peek().kind == .int_lit or (self.peek().kind == .minus and self.peekAt(1).kind == .int_lit)) {
                    const first = try self.parseSignedIntLit();
                    if (self.match(.dot_dot)) {
                        const second = try self.parseSignedIntLit();
                        try type_args.append(self.arena, .{ .int_range = .{ .min = first, .max = second } });
                    } else {
                        try type_args.append(self.arena, .{ .int_const = first });
                    }
                } else {
                    const arg = try self.parseTypeExpr();
                    try type_args.append(self.arena, .{ .type_expr = arg });
                }
                if (!self.match(.comma)) break;
            }
            _ = try self.expect(.gt, "expected '>' after generic type arguments");
        }

        const node = try self.arena.create(ast.TypeExpr);
        node.* = .{
            .path = path,
            .type_args = try type_args.toOwnedSlice(self.arena),
            .span = Span.merge(start, self.previous().span),
        };
        return node;
    }

    fn parseSignedIntLit(self: *Parser) ParseError!i64 {
        var neg = false;
        if (self.match(.minus)) {
            neg = true;
        }
        const tok = try self.expect(.int_lit, "expected integer literal");
        const val = parseIntLit(tok.lexeme) catch {
            self.diags.reportError(tok.span, "invalid integer literal '{s}'", .{tok.lexeme});
            return error.UnexpectedToken;
        };
        return if (neg) -val else val;
    }

    fn parsePath(self: *Parser) ParseError![]const []const u8 {
        var segs: std.ArrayList([]const u8) = .empty;
        const first = try self.expectPathSegment();
        try segs.append(self.arena, first.lexeme);
        while (self.match(.colon_colon)) {
            const next = try self.expectPathSegment();
            try segs.append(self.arena, next.lexeme);
        }
        return segs.toOwnedSlice(self.arena);
    }

    fn expectPathSegment(self: *Parser) ParseError!Token {
        const tok = self.peek();
        if (tok.kind == .ident or tok.kind == .kw_some or tok.kind == .kw_none or tok.kind == .kw_ok or tok.kind == .kw_err) {
            return self.advance();
        }
        if (Token.isReservedFuture(tok.kind)) {
            self.diags.reportError(tok.span, "keyword '{s}' is reserved for a future milestone of SaintLang", .{tok.lexeme});
            return error.UnexpectedToken;
        }
        self.diags.reportError(tok.span, "expected identifier in path, found '{s}'", .{tok.lexeme});
        return error.UnexpectedToken;
    }

    fn parseBlock(self: *Parser) ParseError!ast.Block {
        const open = try self.expect(.lbrace, "expected '{'");
        var stmts: std.ArrayList(*ast.Stmt) = .empty;
        while (!self.isAtEnd() and self.peek().kind != .rbrace) {
            self.skipSemicolons();
            if (self.peek().kind == .rbrace) break;
            if (self.parseStmt()) |stmt| {
                try stmts.append(self.arena, stmt);
            } else |_| {
                self.synchronizeStmt();
            }
            self.skipSemicolons();
        }
        const close = try self.expect(.rbrace, "expected '}'");
        return .{
            .stmts = try stmts.toOwnedSlice(self.arena),
            .span = Span.merge(open.span, close.span),
        };
    }

    fn parseStmt(self: *Parser) ParseError!*ast.Stmt {
        var attr: ?[]const u8 = null;
        var attr_full: ?ast.Attribute = null;
        if (self.peek().kind == .at) {
            const parsed_attr = try self.parseAttribute();
            attr = parsed_attr.name;
            attr_full = parsed_attr;
            self.skipSemicolons();

            // `@a11y(role: "...", label: "...") { ... }` standalone block
            if (std.mem.eql(u8, parsed_attr.name, "a11y") and self.peek().kind == .lbrace) {
                const body = try self.parseBlock();
                const stmt = try self.arena.create(ast.Stmt);
                stmt.* = .{
                    .kind = .{ .a11y_block = .{ .attr = parsed_attr, .body = body } },
                    .attr = parsed_attr.name,
                    .attr_full = parsed_attr,
                    .span = Span.merge(parsed_attr.span, body.span),
                };
                return stmt;
            }
        }

        const tok = self.peek();
        if (Token.isReservedFuture(tok.kind)) {
            self.diags.reportError(tok.span, "keyword '{s}' is reserved for a future milestone of SaintLang", .{tok.lexeme});
            _ = self.advance();
            return error.UnexpectedToken;
        }

        const stmt = switch (tok.kind) {
            .kw_let, .kw_var => try self.parseVarDecl(),
            .kw_return => try self.parseReturnStmt(),
            .kw_if => try self.parseIfStmt(),
            .kw_while => try self.parseWhileStmt(),
            .kw_for => try self.parseForStmt(),
            .kw_match => try self.parseMatchStmt(),
            .kw_comptime => try self.parseComptimeAssertStmt(),
            .kw_parallel => try self.parseParallelStmt(),
            .kw_sync => try self.parseSyncStmt(.non_blocking),
            .kw_sync_wait => try self.parseSyncStmt(.blocking),
            .kw_react => try self.parseReactStmt(),
            .kw_unsafe => try self.parseUnsafeStmt(),
            .kw_window => try self.parseWindowStmt(),
            .kw_view => try self.parseViewStmt(),
            else => try self.parseExprOrAssignStmt(),
        };
        if (attr != null) {
            stmt.attr = attr;
            stmt.attr_full = attr_full;
        }
        return stmt;
    }

    fn parseUnsafeStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_unsafe, "expected 'unsafe'");
        const block = try self.parseBlock();
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .unsafe_block = block },
            .span = Span.merge(kw.span, block.span),
        };
        return stmt;
    }

    fn parseWindowStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_window, "expected 'window'");
        _ = try self.expect(.lparen, "expected '(' after 'window'");
        const title = try self.parseExpr(true);
        _ = try self.expect(.comma, "expected ',' after window title");
        const w = try self.parseExpr(true);
        _ = try self.expect(.comma, "expected ',' after window width");
        const h = try self.parseExpr(true);
        _ = try self.expect(.rparen, "expected ')' after window dimensions");
        const body = try self.parseBlock();
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .window_block = .{ .title = title, .width = w, .height = h, .body = body } },
            .span = Span.merge(kw.span, body.span),
        };
        return stmt;
    }

    fn parseViewStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_view, "expected 'view'");
        const block = try self.parseBlock();
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .view_block = block },
            .span = Span.merge(kw.span, block.span),
        };
        return stmt;
    }

    fn parseComptimeAssertStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_comptime, "expected 'comptime'");
        _ = try self.expect(.kw_assert, "expected 'assert' after 'comptime'");
        _ = try self.expect(.lparen, "expected '(' after 'comptime assert'");
        const cond = try self.parseExpr(true);
        const close = try self.expect(.rparen, "expected ')' after comptime assert condition");
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .comptime_assert = cond },
            .span = Span.merge(kw.span, close.span),
        };
        return stmt;
    }

    fn parseParallelStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_parallel, "expected 'parallel'");
        if (self.match(.kw_for)) {
            const is_inout = self.match(.kw_inout);
            const binding_tok = try self.expect(.ident, "expected loop variable name");
            _ = try self.expect(.kw_in, "expected 'in' in parallel for loop");
            const iterable = try self.parseExpr(false);
            const body = try self.parseBlock();
            const stmt = try self.arena.create(ast.Stmt);
            stmt.* = .{
                .kind = .{ .parallel_for = .{
                    .is_inout = is_inout,
                    .binding = binding_tok.lexeme,
                    .iterable = iterable,
                    .body = body,
                } },
                .span = Span.merge(kw.span, body.span),
            };
            return stmt;
        }
        const block = try self.parseBlock();
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .parallel_block = block },
            .span = Span.merge(kw.span, block.span),
        };
        return stmt;
    }

    fn parseSyncStmt(self: *Parser, kind: ast.Stmt.SyncKind) ParseError!*ast.Stmt {
        const kw = self.advance();
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .sync_stmt = kind },
            .span = kw.span,
        };
        return stmt;
    }

    fn parseReactStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_react, "expected 'react'");
        const block = try self.parseBlock();
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .react_block = block },
            .span = Span.merge(kw.span, block.span),
        };
        return stmt;
    }

    fn parseVarDecl(self: *Parser) ParseError!*ast.Stmt {
        const kw = self.advance();
        const is_mut = kw.kind == .kw_var;
        const name_tok = try self.expect(.ident, "expected variable name");
        var ty: ?*ast.TypeExpr = null;
        if (self.match(.colon)) {
            ty = try self.parseTypeExpr();
        }
        _ = try self.expect(.eq, "expected '=' in variable declaration");
        const init_expr = try self.parseExpr(true);
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .var_decl = .{
                .is_mut = is_mut,
                .name = name_tok.lexeme,
                .type_expr = ty,
                .init = init_expr,
            } },
            .span = Span.merge(kw.span, init_expr.span),
        };
        return stmt;
    }

    fn parseReturnStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_return, "expected 'return'");
        var val: ?*ast.Expr = null;
        if (self.peek().kind != .semicolon and self.peek().kind != .rbrace and !self.isAtEnd()) {
            val = try self.parseExpr(true);
        }
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .return_stmt = .{ .value = val } },
            .span = if (val) |v| Span.merge(kw.span, v.span) else kw.span,
        };
        return stmt;
    }

    fn parseIfStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_if, "expected 'if'");
        const cond = try self.parseExpr(false);
        const then_block = try self.parseBlock();

        const saved = self.pos;
        self.skipSemicolons();
        var else_branch: ?ast.Stmt.ElseBranch = null;
        if (self.match(.kw_else)) {
            if (self.peek().kind == .kw_if) {
                const elif = try self.parseIfStmt();
                else_branch = .{ .else_if = elif };
            } else {
                const eb = try self.parseBlock();
                else_branch = .{ .block = eb };
            }
        } else {
            self.pos = saved;
        }

        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .if_stmt = .{
                .cond = cond,
                .then_block = then_block,
                .else_branch = else_branch,
            } },
            .span = Span.merge(kw.span, self.previous().span),
        };
        return stmt;
    }

    fn parseWhileStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_while, "expected 'while'");
        const cond = try self.parseExpr(false);
        const body = try self.parseBlock();
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .while_stmt = .{ .cond = cond, .body = body } },
            .span = Span.merge(kw.span, body.span),
        };
        return stmt;
    }

    fn parseForStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_for, "expected 'for'");
        const is_inout = self.match(.kw_inout);
        const binding_tok = try self.expect(.ident, "expected loop variable name");
        _ = try self.expect(.kw_in, "expected 'in' in for loop");
        const iterable = try self.parseExpr(false);
        var key_expr: ?*ast.Expr = null;
        if (self.match(.kw_key)) {
            key_expr = try self.parseExpr(false);
        }
        const body = try self.parseBlock();
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .for_stmt = .{
                .is_inout = is_inout,
                .binding = binding_tok.lexeme,
                .iterable = iterable,
                .key_expr = key_expr,
                .body = body,
            } },
            .span = Span.merge(kw.span, body.span),
        };
        return stmt;
    }

    fn parseMatchStmt(self: *Parser) ParseError!*ast.Stmt {
        const kw = try self.expect(.kw_match, "expected 'match'");
        const scrutinee = try self.parseExpr(false);
        _ = try self.expect(.lbrace, "expected '{' after match expression");

        var arms: std.ArrayList(ast.MatchArm) = .empty;
        while (!self.isAtEnd() and self.peek().kind != .rbrace) {
            self.skipSemicolons();
            if (self.peek().kind == .rbrace) break;
            const arm = try self.parseMatchArm();
            try arms.append(self.arena, arm);
            _ = self.match(.comma);
            self.skipSemicolons();
        }
        const close = try self.expect(.rbrace, "expected '}' to close match");
        const stmt = try self.arena.create(ast.Stmt);
        stmt.* = .{
            .kind = .{ .match_stmt = .{
                .scrutinee = scrutinee,
                .arms = try arms.toOwnedSlice(self.arena),
            } },
            .span = Span.merge(kw.span, close.span),
        };
        return stmt;
    }

    fn parseMatchArm(self: *Parser) ParseError!ast.MatchArm {
        const pat = try self.parsePattern();
        _ = try self.expect(.fat_arrow, "expected '=>' after match pattern");
        const body: ast.MatchArm.Body = if (self.peek().kind == .lbrace)
            .{ .block = try self.parseBlock() }
        else
            .{ .expr = try self.parseExpr(true) };
        return .{
            .pattern = pat,
            .body = body,
            .span = Span.merge(pat.span, self.previous().span),
        };
    }

    fn parsePattern(self: *Parser) ParseError!ast.Pattern {
        const tok = self.peek();
        if (tok.kind == .ident and std.mem.eql(u8, tok.lexeme, "_")) {
            _ = self.advance();
            return .{ .kind = .wildcard, .span = tok.span };
        }
        if (tok.kind == .int_lit) {
            _ = self.advance();
            const val = parseIntLit(tok.lexeme) catch 0;
            return .{ .kind = .{ .int_lit = val }, .span = tok.span };
        }
        if (tok.kind == .minus and self.peekAt(1).kind == .int_lit) {
            _ = self.advance();
            const num = self.advance();
            const val = -(parseIntLit(num.lexeme) catch 0);
            return .{ .kind = .{ .int_lit = val }, .span = Span.merge(tok.span, num.span) };
        }
        if (tok.kind == .float_lit) {
            _ = self.advance();
            const val = parseFloatLit(tok.lexeme) catch 0.0;
            return .{ .kind = .{ .float_lit = val }, .span = tok.span };
        }
        if (tok.kind == .string_lit) {
            _ = self.advance();
            const unesc = try unescapeString(self.arena, tok.lexeme);
            return .{ .kind = .{ .string_lit = unesc }, .span = tok.span };
        }
        if (tok.kind == .char_lit) {
            _ = self.advance();
            const ch = parseCharLit(tok.lexeme);
            return .{ .kind = .{ .char_lit = ch }, .span = tok.span };
        }
        if (tok.kind == .kw_true or tok.kind == .kw_false) {
            _ = self.advance();
            return .{ .kind = .{ .bool_lit = tok.kind == .kw_true }, .span = tok.span };
        }

        const start = tok.span;
        const path = try self.parsePath();
        var bindings: std.ArrayList([]const u8) = .empty;
        if (self.match(.lparen)) {
            if (self.peek().kind != .rparen) {
                while (true) {
                    const b = try self.expect(.ident, "expected binding identifier in pattern");
                    try bindings.append(self.arena, b.lexeme);
                    if (!self.match(.comma)) break;
                }
            }
            _ = try self.expect(.rparen, "expected ')' after pattern bindings");
        } else if (self.match(.lbrace)) {
            if (self.peek().kind != .rbrace) {
                while (true) {
                    const b = try self.expect(.ident, "expected field binding identifier in pattern");
                    try bindings.append(self.arena, b.lexeme);
                    if (!self.match(.comma)) break;
                    if (self.peek().kind == .rbrace) break;
                }
            }
            _ = try self.expect(.rbrace, "expected '}' after struct pattern bindings");
        }
        return .{
            .kind = .{ .path = .{
                .path = path,
                .bindings = try bindings.toOwnedSlice(self.arena),
            } },
            .span = Span.merge(start, self.previous().span),
        };
    }

    fn parseExprOrAssignStmt(self: *Parser) ParseError!*ast.Stmt {
        const expr = try self.parseExpr(true);
        const assign_op: ?ast.AssignOp = switch (self.peek().kind) {
            .eq => .assign,
            .plus_eq => .add_assign,
            .minus_eq => .sub_assign,
            .star_eq => .mul_assign,
            .slash_eq => .div_assign,
            else => null,
        };

        const stmt = try self.arena.create(ast.Stmt);
        if (assign_op) |op| {
            _ = self.advance();
            const val = try self.parseExpr(true);
            stmt.* = .{
                .kind = .{ .assign_stmt = .{
                    .target = expr,
                    .op = op,
                    .value = val,
                } },
                .span = Span.merge(expr.span, val.span),
            };
        } else {
            stmt.* = .{
                .kind = .{ .expr_stmt = expr },
                .span = expr.span,
            };
        }
        return stmt;
    }

    // -------------------------------------------------------------------------
    // Pratt Expression Parser
    // -------------------------------------------------------------------------

    fn parseExpr(self: *Parser, allow_struct_init: bool) ParseError!*ast.Expr {
        if (self.match(.at)) {
            const attr_tok = try self.expect(.ident, "expected attribute name after '@'");
            const inner = try self.parseBinary(1, allow_struct_init);
            inner.attr = attr_tok.lexeme;
            return inner;
        }
        if (self.match(.kw_bg)) {
            const kw = self.previous();
            const inner = try self.parseBinary(1, allow_struct_init);
            const node = try self.arena.create(ast.Expr);
            node.* = .{
                .kind = .{ .bg_expr = inner },
                .span = Span.merge(kw.span, inner.span),
            };
            return node;
        }
        return self.parseBinary(1, allow_struct_init);
    }

    fn getPrecedence(kind: Token.Kind) u8 {
        return switch (kind) {
            .pipe_pipe => 1,
            .amp_amp => 2,
            .eq_eq, .bang_eq => 3,
            .lt, .lt_eq, .gt, .gt_eq => 4,
            .plus, .minus => 5,
            .star, .slash, .percent => 6,
            else => 0,
        };
    }

    fn tokenToBinaryOp(kind: Token.Kind) ast.BinaryOp {
        return switch (kind) {
            .plus => .add,
            .minus => .sub,
            .star => .mul,
            .slash => .div,
            .percent => .mod,
            .lt => .lt,
            .lt_eq => .lt_eq,
            .gt => .gt,
            .gt_eq => .gt_eq,
            .eq_eq => .eq,
            .bang_eq => .neq,
            .amp_amp => .and_op,
            .pipe_pipe => .or_op,
            else => unreachable,
        };
    }

    fn parseBinary(self: *Parser, min_prec: u8, allow_struct_init: bool) ParseError!*ast.Expr {
        var left = try self.parseUnary(allow_struct_init);

        while (true) {
            const prec = getPrecedence(self.peek().kind);
            if (prec < min_prec) break;
            const op_tok = self.advance();
            const op = tokenToBinaryOp(op_tok.kind);
            const right = try self.parseBinary(prec + 1, allow_struct_init);
            const node = try self.arena.create(ast.Expr);
            node.* = .{
                .kind = .{ .binary = .{
                    .op = op,
                    .left = left,
                    .right = right,
                } },
                .span = Span.merge(left.span, right.span),
            };
            left = node;
        }

        return left;
    }

    fn parseUnary(self: *Parser, allow_struct_init: bool) ParseError!*ast.Expr {
        const tok = self.peek();
        if (tok.kind == .minus or tok.kind == .bang or tok.kind == .star or tok.kind == .amp) {
            _ = self.advance();
            const operand = try self.parseUnary(allow_struct_init);
            const node = try self.arena.create(ast.Expr);
            const op: ast.UnaryOp = switch (tok.kind) {
                .minus => .neg,
                .bang => .not,
                .star => .deref,
                .amp => .addr_of,
                else => unreachable,
            };
            node.* = .{
                .kind = .{ .unary = .{
                    .op = op,
                    .operand = operand,
                } },
                .span = Span.merge(tok.span, operand.span),
            };
            return node;
        }
        return self.parsePostfix(allow_struct_init);
    }

    fn parsePostfix(self: *Parser, allow_struct_init: bool) ParseError!*ast.Expr {
        var expr = try self.parsePrimary(allow_struct_init);

        while (true) {
            if (self.match(.lparen)) {
                var args: std.ArrayList(ast.CallArg) = .empty;
                if (self.peek().kind != .rparen) {
                    while (true) {
                        self.skipSemicolons();
                        if (self.peek().kind == .rparen) break;
                        const arg_start = self.peek().span;
                        var mode: ast.ParamMode = .let;
                        if (self.match(.kw_inout)) {
                            mode = .inout;
                        } else if (self.match(.kw_move)) {
                            mode = .move;
                        }
                        const arg_expr = try self.parseExpr(true);
                        try args.append(self.arena, .{
                            .mode = mode,
                            .expr = arg_expr,
                            .span = Span.merge(arg_start, arg_expr.span),
                        });
                        if (!self.match(.comma)) break;
                    }
                }
                const close = try self.expect(.rparen, "expected ')' after call arguments");
                const node = try self.arena.create(ast.Expr);
                node.* = .{
                    .kind = .{ .call = .{
                        .callee = expr,
                        .args = try args.toOwnedSlice(self.arena),
                    } },
                    .span = Span.merge(expr.span, close.span),
                };
                expr = node;
            } else if (self.match(.dot)) {
                const field_tok = try self.expect(.ident, "expected field or method name after '.'");
                const node = try self.arena.create(ast.Expr);
                node.* = .{
                    .kind = .{ .field_access = .{
                        .object = expr,
                        .field = field_tok.lexeme,
                    } },
                    .span = Span.merge(expr.span, field_tok.span),
                };
                expr = node;
            } else if (self.match(.lbracket)) {
                const idx = try self.parseExpr(true);
                const close = try self.expect(.rbracket, "expected ']' after index expression");
                const node = try self.arena.create(ast.Expr);
                node.* = .{
                    .kind = .{ .index = .{
                        .object = expr,
                        .index = idx,
                    } },
                    .span = Span.merge(expr.span, close.span),
                };
                expr = node;
            } else if (self.match(.question)) {
                const q = self.previous();
                const node = try self.arena.create(ast.Expr);
                node.* = .{
                    .kind = .{ .try_expr = expr },
                    .span = Span.merge(expr.span, q.span),
                };
                expr = node;
            } else {
                break;
            }
        }

        return expr;
    }

    fn parsePrimary(self: *Parser, allow_struct_init: bool) ParseError!*ast.Expr {
        const tok = self.peek();
        if (Token.isReservedFuture(tok.kind)) {
            self.diags.reportError(tok.span, "keyword '{s}' is reserved for a future milestone of SaintLang", .{tok.lexeme});
            _ = self.advance();
            return error.UnexpectedToken;
        }

        switch (tok.kind) {
            .int_lit => {
                _ = self.advance();
                const val = parseIntLit(tok.lexeme) catch {
                    self.diags.reportError(tok.span, "invalid integer literal '{s}'", .{tok.lexeme});
                    return error.UnexpectedToken;
                };
                const node = try self.arena.create(ast.Expr);
                node.* = .{ .kind = .{ .int_lit = val }, .span = tok.span };
                return node;
            },
            .float_lit => {
                _ = self.advance();
                const val = parseFloatLit(tok.lexeme) catch {
                    self.diags.reportError(tok.span, "invalid float literal '{s}'", .{tok.lexeme});
                    return error.UnexpectedToken;
                };
                const node = try self.arena.create(ast.Expr);
                node.* = .{ .kind = .{ .float_lit = val }, .span = tok.span };
                return node;
            },
            .string_lit => {
                _ = self.advance();
                const val = try unescapeString(self.arena, tok.lexeme);
                const node = try self.arena.create(ast.Expr);
                node.* = .{ .kind = .{ .string_lit = val }, .span = tok.span };
                return node;
            },
            .char_lit => {
                _ = self.advance();
                const val = parseCharLit(tok.lexeme);
                const node = try self.arena.create(ast.Expr);
                node.* = .{ .kind = .{ .char_lit = val }, .span = tok.span };
                return node;
            },
            .kw_true, .kw_false => {
                _ = self.advance();
                const node = try self.arena.create(ast.Expr);
                node.* = .{ .kind = .{ .bool_lit = tok.kind == .kw_true }, .span = tok.span };
                return node;
            },
            .lparen => {
                _ = self.advance();
                const inner = try self.parseExpr(true);
                _ = try self.expect(.rparen, "expected ')'");
                return inner;
            },
            .lbracket => {
                const open = self.advance();
                var elems: std.ArrayList(*ast.Expr) = .empty;
                if (self.peek().kind != .rbracket) {
                    while (true) {
                        self.skipSemicolons();
                        if (self.peek().kind == .rbracket) break;
                        const e = try self.parseExpr(true);
                        try elems.append(self.arena, e);
                        if (!self.match(.comma)) break;
                    }
                }
                const close = try self.expect(.rbracket, "expected ']'");
                const node = try self.arena.create(ast.Expr);
                node.* = .{
                    .kind = .{ .list_lit = try elems.toOwnedSlice(self.arena) },
                    .span = Span.merge(open.span, close.span),
                };
                return node;
            },
            .ident, .kw_some, .kw_none, .kw_ok, .kw_err => {
                const start = tok.span;
                const path = try self.parsePath();
                if (allow_struct_init and self.peek().kind == .lbrace) {
                    _ = self.advance(); // {
                    var fields: std.ArrayList(ast.FieldInit) = .empty;
                    while (!self.isAtEnd() and self.peek().kind != .rbrace) {
                        self.skipSemicolons();
                        if (self.peek().kind == .rbrace) break;
                        const fname = try self.expect(.ident, "expected field name in struct literal");
                        _ = try self.expect(.colon, "expected ':' after field name");
                        const fval = try self.parseExpr(true);
                        try fields.append(self.arena, .{
                            .name = fname.lexeme,
                            .value = fval,
                            .span = Span.merge(fname.span, fval.span),
                        });
                        if (!self.match(.comma)) {
                            self.skipSemicolons();
                            break;
                        }
                        self.skipSemicolons();
                    }
                    const close = try self.expect(.rbrace, "expected '}' after struct literal");
                    const node = try self.arena.create(ast.Expr);
                    node.* = .{
                        .kind = .{ .struct_init = .{
                            .path = path,
                            .fields = try fields.toOwnedSlice(self.arena),
                        } },
                        .span = Span.merge(start, close.span),
                    };
                    return node;
                }
                const node = try self.arena.create(ast.Expr);
                node.* = .{
                    .kind = .{ .path = path },
                    .span = Span.merge(start, self.previous().span),
                };
                return node;
            },
            else => {
                self.diags.reportError(tok.span, "expected expression, found '{s}'", .{tok.lexeme});
                return error.UnexpectedToken;
            },
        }
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    fn isAtEnd(self: *const Parser) bool {
        return self.peek().kind == .eof;
    }

    fn peek(self: *const Parser) Token {
        if (self.pos >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[self.pos];
    }

    fn peekAt(self: *const Parser, offset: usize) Token {
        if (self.pos + offset >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[self.pos + offset];
    }

    fn previous(self: *const Parser) Token {
        if (self.pos == 0) return self.tokens[0];
        return self.tokens[self.pos - 1];
    }

    fn advance(self: *Parser) Token {
        const tok = self.peek();
        if (!self.isAtEnd()) self.pos += 1;
        return tok;
    }

    fn match(self: *Parser, kind: Token.Kind) bool {
        if (self.peek().kind == kind) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    fn expect(self: *Parser, kind: Token.Kind, msg: []const u8) ParseError!Token {
        if (self.peek().kind == kind) {
            return self.advance();
        }
        const tok = self.peek();
        self.diags.reportError(tok.span, "{s}, found '{s}'", .{ msg, tok.lexeme });
        return error.UnexpectedToken;
    }

    fn skipSemicolons(self: *Parser) void {
        while (self.peek().kind == .semicolon) {
            _ = self.advance();
        }
    }

    fn synchronizeTopLevel(self: *Parser) void {
        while (!self.isAtEnd()) {
            switch (self.peek().kind) {
                .kw_fn, .kw_struct, .kw_enum, .kw_machine, .kw_pub, .kw_import => return,
                else => _ = self.advance(),
            }
        }
    }

    fn synchronizeStmt(self: *Parser) void {
        while (!self.isAtEnd()) {
            if (self.peek().kind == .semicolon) {
                _ = self.advance();
                return;
            }
            if (self.peek().kind == .rbrace) return;
            _ = self.advance();
        }
    }
};

fn parseIntLit(lexeme: []const u8) !i64 {
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    for (lexeme) |c| {
        if (c == '_') continue;
        if (len >= buf.len) return error.Overflow;
        buf[len] = c;
        len += 1;
    }
    return std.fmt.parseInt(i64, buf[0..len], 10);
}

fn parseFloatLit(lexeme: []const u8) !f64 {
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    for (lexeme) |c| {
        if (c == '_') continue;
        if (len >= buf.len) return error.Overflow;
        buf[len] = c;
        len += 1;
    }
    return std.fmt.parseFloat(f64, buf[0..len]);
}

fn parseCharLit(lexeme: []const u8) u8 {
    if (lexeme.len < 3) return 0;
    const inner = lexeme[1 .. lexeme.len - 1];
    if (inner.len == 2 and inner[0] == '\\') {
        return switch (inner[1]) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '\\' => '\\',
            '\'' => '\'',
            '0' => 0,
            else => inner[1],
        };
    }
    return inner[0];
}

fn unescapeString(arena: std.mem.Allocator, lexeme: []const u8) ![]const u8 {
    if (lexeme.len < 2) return "";
    const inner = lexeme[1 .. lexeme.len - 1];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        if (inner[i] == '\\' and i + 1 < inner.len) {
            i += 1;
            const ch: u8 = switch (inner[i]) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                '\\' => '\\',
                '"' => '"',
                '0' => 0,
                else => inner[i],
            };
            try out.append(arena, ch);
        } else {
            try out.append(arena, inner[i]);
        }
    }
    return out.toOwnedSlice(arena);
}

test "parser basic program and M2 constructs" {
    const gpa = std.testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();

    const src =
        \\machine Conn {
        \\    Idle,
        \\    Active { id: int },
        \\    transitions {
        \\        Idle -> Active,
        \\    }
        \\}
        \\
        \\fn clamp(x: int<0..100>) -> int requires(x >= 0) {
        \\    comptime assert(1 + 1 == 2)
        \\    return x
        \\}
        \\
        \\fn main() {
        \\    var a = bg clamp(50)
        \\    sync_wait
        \\    react {
        \\        print(a)
        \\    }
        \\}
    ;
    const fid = try diags.addFile("test.st", src);
    var lexer = @import("lexer.zig").Lexer.init(gpa, fid, src, &diags);
    const toks = try lexer.tokenize();
    defer gpa.free(toks);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var parser = Parser.init(arena.allocator(), toks, &diags);
    const prog = try parser.parseProgram();
    try std.testing.expect(!diags.hasErrors());
    try std.testing.expectEqual(@as(usize, 3), prog.decls.len);
}
