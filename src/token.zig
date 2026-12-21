const std = @import("std");
const Span = @import("span.zig").Span;

pub const Token = struct {
    kind: Kind,
    span: Span,
    lexeme: []const u8,
    /// True if this semicolon was inserted automatically by ASI.
    is_virtual: bool = false,

    pub const Kind = enum {
        // Literals & identifiers
        ident,
        int_lit,
        float_lit,
        string_lit,
        char_lit,

        // M1 active keywords
        kw_fn,
        kw_struct,
        kw_enum,
        kw_import,
        kw_pub,
        kw_let,
        kw_var,
        kw_inout,
        kw_move,
        kw_if,
        kw_else,
        kw_while,
        kw_for,
        kw_in,
        kw_match,
        kw_return,
        kw_true,
        kw_false,
        kw_some,
        kw_none,
        kw_ok,
        kw_err,

        // Future milestone reserved keywords (M2-M4)
        kw_parallel,
        kw_bg,
        kw_sync,
        kw_sync_wait,
        kw_view,
        kw_window,
        kw_machine,
        kw_transitions,
        kw_requires,
        kw_comptime,
        kw_extern,
        kw_unsafe,
        kw_key,
        kw_type,

        // Delimiters & punctuation
        lparen, // (
        rparen, // )
        lbrace, // {
        rbrace, // }
        lbracket, // [
        rbracket, // ]
        comma, // ,
        dot, // .
        colon, // :
        colon_colon, // ::
        semicolon, // ;
        arrow, // ->
        fat_arrow, // =>
        question, // ?
        at, // @

        // Operators
        plus, // +
        minus, // -
        star, // *
        slash, // /
        percent, // %
        eq, // =
        plus_eq, // +=
        minus_eq, // -=
        star_eq, // *=
        slash_eq, // /=
        eq_eq, // ==
        bang_eq, // !=
        lt, // <
        lt_eq, // <=
        gt, // >
        gt_eq, // >=
        amp_amp, // &&
        pipe_pipe, // ||
        bang, // !

        // Special
        eof,
        invalid,
    };

    pub fn isReservedFuture(kind: Kind) bool {
        return switch (kind) {
            .kw_parallel,
            .kw_bg,
            .kw_sync,
            .kw_sync_wait,
            .kw_view,
            .kw_window,
            .kw_machine,
            .kw_transitions,
            .kw_requires,
            .kw_comptime,
            .kw_extern,
            .kw_unsafe,
            .kw_key,
            .kw_type,
            => true,
            else => false,
        };
    }

    pub fn triggersAsi(kind: Kind) bool {
        return switch (kind) {
            .ident,
            .int_lit,
            .float_lit,
            .string_lit,
            .char_lit,
            .kw_true,
            .kw_false,
            .kw_none,
            .rparen,
            .rbracket,
            .rbrace,
            .question,
            .kw_return,
            .kw_sync,
            .kw_sync_wait,
            => true,
            else => false,
        };
    }
};

pub const keywords = std.StaticStringMap(Token.Kind).initComptime(.{
    // M1 active keywords
    .{ "fn", .kw_fn },
    .{ "struct", .kw_struct },
    .{ "enum", .kw_enum },
    .{ "import", .kw_import },
    .{ "pub", .kw_pub },
    .{ "let", .kw_let },
    .{ "var", .kw_var },
    .{ "inout", .kw_inout },
    .{ "move", .kw_move },
    .{ "if", .kw_if },
    .{ "else", .kw_else },
    .{ "while", .kw_while },
    .{ "for", .kw_for },
    .{ "in", .kw_in },
    .{ "match", .kw_match },
    .{ "return", .kw_return },
    .{ "true", .kw_true },
    .{ "false", .kw_false },
    .{ "Some", .kw_some },
    .{ "None", .kw_none },
    .{ "Ok", .kw_ok },
    .{ "Err", .kw_err },

    // Reserved for M2-M4
    .{ "parallel", .kw_parallel },
    .{ "bg", .kw_bg },
    .{ "sync", .kw_sync },
    .{ "sync_wait", .kw_sync_wait },
    .{ "view", .kw_view },
    .{ "window", .kw_window },
    .{ "machine", .kw_machine },
    .{ "transitions", .kw_transitions },
    .{ "requires", .kw_requires },
    .{ "comptime", .kw_comptime },
    .{ "extern", .kw_extern },
    .{ "unsafe", .kw_unsafe },
    .{ "key", .kw_key },
    .{ "type", .kw_type },
});
