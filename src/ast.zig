const std = @import("std");
const Span = @import("span.zig").Span;

pub const Program = struct {
    imports: []const ImportDecl,
    decls: []const TopDecl,
    span: Span,
};

pub const ImportDecl = struct {
    path: []const []const u8,
    span: Span,
};

pub const AttrArg = struct {
    name: ?[]const u8 = null, // null for flag-style args like @arg(positional)
    value: Value,
    span: Span,

    pub const Value = union(enum) {
        flag: []const u8,
        string_lit: []const u8,
        char_lit: u8,
        int_lit: i64,
        bool_lit: bool,
    };
};

pub const Attribute = struct {
    name: []const u8,
    args: []const AttrArg = &.{},
    span: Span,

    pub fn getStringArg(self: Attribute, key: []const u8) ?[]const u8 {
        for (self.args) |a| {
            if (a.name != null and std.mem.eql(u8, a.name.?, key) and a.value == .string_lit) {
                return a.value.string_lit;
            }
        }
        return null;
    }

    pub fn getCharArg(self: Attribute, key: []const u8) ?u8 {
        for (self.args) |a| {
            if (a.name != null and std.mem.eql(u8, a.name.?, key) and a.value == .char_lit) {
                return a.value.char_lit;
            }
        }
        return null;
    }

    pub fn hasFlag(self: Attribute, flag: []const u8) bool {
        for (self.args) |a| {
            if (a.value == .flag and std.mem.eql(u8, a.value.flag, flag)) return true;
        }
        return false;
    }
};

pub const ExternFnDecl = struct {
    name: []const u8,
    params: []const Param,
    return_type: ?*TypeExpr,
    span: Span,
};

pub const ExternBlock = struct {
    abi: []const u8, // "C"
    library: ?[]const u8, // e.g., "c", "m", "SDL3"
    fns: []const ExternFnDecl,
    span: Span,
};

pub const TopDecl = struct {
    is_pub: bool,
    attr: ?[]const u8 = null,
    attr_full: ?Attribute = null,
    kind: Kind,
    span: Span,

    pub const Kind = union(enum) {
        fn_decl: FnDecl,
        struct_decl: StructDecl,
        enum_decl: EnumDecl,
        machine_decl: MachineDecl,
        extern_block: ExternBlock,
        comptime_assert: *Expr,
    };
};

pub const StructDecl = struct {
    name: []const u8,
    generic_params: []const []const u8,
    fields: []const FieldDecl,
    span: Span,
};

pub const FieldDecl = struct {
    attr: ?Attribute = null,
    name: []const u8,
    type_expr: *TypeExpr,
    default_value: ?*Expr,
    span: Span,
};

pub const EnumDecl = struct {
    name: []const u8,
    generic_params: []const []const u8,
    variants: []const VariantDecl,
    span: Span,
};

pub const VariantDecl = struct {
    attr: ?[]const u8, // e.g., "default" from @default
    name: []const u8,
    payload: Payload,
    span: Span,

    pub const Payload = union(enum) {
        unit,
        tuple: []const *TypeExpr,
        struct_fields: []const FieldDecl,
    };
};

pub const MachineTransition = struct {
    from_state: []const u8,
    to_state: []const u8,
    span: Span,
};

pub const MachineDecl = struct {
    name: []const u8,
    states: []const VariantDecl,
    transitions: []const MachineTransition,
    span: Span,
};

pub const ParamMode = enum {
    let,
    inout,
    move,
};

pub const Param = struct {
    mode: ParamMode,
    name: []const u8,
    type_expr: *TypeExpr,
    span: Span,
};

pub const FnDecl = struct {
    name: []const u8,
    generic_params: []const []const u8,
    params: []const Param,
    return_type: ?*TypeExpr,
    requires_clauses: []const *Expr = &.{},
    body: Block,
    span: Span,
};

pub const TypeArg = union(enum) {
    type_expr: *TypeExpr,
    int_const: i64,
    int_range: struct {
        min: i64,
        max: i64,
    },
};

pub const TypeExpr = struct {
    path: []const []const u8,
    type_args: []const TypeArg,
    span: Span,
};

pub const Block = struct {
    stmts: []const *Stmt,
    span: Span,
};

pub const AssignOp = enum {
    assign, // =
    add_assign, // +=
    sub_assign, // -=
    mul_assign, // *=
    div_assign, // /=
};

pub const Stmt = struct {
    kind: Kind,
    attr: ?[]const u8 = null, // e.g. @runtime_check, @warn_lock
    attr_full: ?Attribute = null, // e.g. @a11y(role: "...", label: "...")
    span: Span,

    pub const Kind = union(enum) {
        var_decl: VarDecl,
        return_stmt: ReturnStmt,
        if_stmt: IfStmt,
        while_stmt: WhileStmt,
        for_stmt: ForStmt,
        match_stmt: MatchStmt,
        assign_stmt: AssignStmt,
        expr_stmt: *Expr,
        comptime_assert: *Expr,
        parallel_block: Block,
        parallel_for: ForStmt,
        sync_stmt: SyncKind,
        react_block: Block,
        unsafe_block: Block,
        window_block: WindowBlock,
        view_block: Block,
        a11y_block: A11yBlock,
    };

    pub const WindowBlock = struct {
        title: *Expr,
        width: *Expr,
        height: *Expr,
        body: Block,
    };

    pub const A11yBlock = struct {
        attr: Attribute,
        body: Block,
    };

    pub const SyncKind = enum {
        non_blocking, // sync
        blocking, // sync_wait
    };

    pub const VarDecl = struct {
        is_mut: bool,
        name: []const u8,
        type_expr: ?*TypeExpr,
        init: *Expr,
    };

    pub const ReturnStmt = struct {
        value: ?*Expr,
    };

    pub const ElseBranch = union(enum) {
        block: Block,
        else_if: *Stmt,
    };

    pub const IfStmt = struct {
        cond: *Expr,
        then_block: Block,
        else_branch: ?ElseBranch,
    };

    pub const WhileStmt = struct {
        cond: *Expr,
        body: Block,
    };

    pub const ForStmt = struct {
        is_inout: bool,
        binding: []const u8,
        iterable: *Expr,
        key_expr: ?*Expr = null,
        body: Block,
    };

    pub const MatchStmt = struct {
        scrutinee: *Expr,
        arms: []const MatchArm,
    };

    pub const AssignStmt = struct {
        target: *Expr,
        op: AssignOp,
        value: *Expr,
    };
};

pub const MatchArm = struct {
    pattern: Pattern,
    body: Body,
    span: Span,

    pub const Body = union(enum) {
        expr: *Expr,
        block: Block,
    };
};

pub const Pattern = struct {
    kind: Kind,
    span: Span,

    pub const PathPattern = struct {
        path: []const []const u8,
        bindings: []const []const u8,
    };

    pub const Kind = union(enum) {
        wildcard,
        int_lit: i64,
        float_lit: f64,
        string_lit: []const u8,
        char_lit: u8,
        bool_lit: bool,
        path: PathPattern,
    };
};

pub const UnaryOp = enum {
    neg,
    not,
    deref,
    addr_of,
};

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    lt,
    lt_eq,
    gt,
    gt_eq,
    eq,
    neq,
    and_op,
    or_op,
};

pub const CallArg = struct {
    mode: ParamMode,
    expr: *Expr,
    span: Span,
};

pub const FieldInit = struct {
    name: []const u8,
    value: *Expr,
    span: Span,
};

pub const Expr = struct {
    kind: Kind,
    attr: ?[]const u8 = null, // e.g., @runtime_check
    span: Span,

    pub const Kind = union(enum) {
        int_lit: i64,
        float_lit: f64,
        string_lit: []const u8,
        char_lit: u8,
        bool_lit: bool,
        path: []const []const u8,
        struct_init: struct {
            path: []const []const u8,
            fields: []const FieldInit,
        },
        list_lit: []const *Expr,
        call: struct {
            callee: *Expr,
            args: []const CallArg,
        },
        field_access: struct {
            object: *Expr,
            field: []const u8,
        },
        index: struct {
            object: *Expr,
            index: *Expr,
        },
        try_expr: *Expr,
        bg_expr: *Expr,
        unary: struct {
            op: UnaryOp,
            operand: *Expr,
        },
        binary: struct {
            op: BinaryOp,
            left: *Expr,
            right: *Expr,
        },
    };
};
