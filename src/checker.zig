const std = @import("std");
const span_mod = @import("span.zig");
const Span = span_mod.Span;
const Diagnostics = span_mod.Diagnostics;
const ast = @import("ast.zig");
const types_mod = @import("types.zig");
const Type = types_mod.Type;
const TypeRegistry = types_mod.TypeRegistry;
const SymbolTable = types_mod.SymbolTable;
const VarInfo = types_mod.VarInfo;
const StructId = types_mod.StructId;
const EnumId = types_mod.EnumId;

pub const EnumVariantRef = struct {
    enum_id: ?EnumId, // null for built-in Option/Result
    variant_name: []const u8,
    variant_index: usize,
};

pub const CallTarget = union(enum) {
    user_fn: []const u8,
    builtin_print,
    builtin_cmd,
    builtin_file_read_text,
    builtin_file_write_text,
    builtin_type_default: *const Type,
    option_some: *const Type,
    result_ok: *const Type,
    result_err: *const Type,
    enum_variant: EnumVariantRef,
    method: MethodKind,

    pub const MethodKind = enum {
        list_push,
        list_len,
        list_resize,
        list_clone,
        string_clone,
        string_len,
        string_trim,
        cmd_pipe,
        cmd_output,
        value_clone,
    };
};

pub const TypedProgram = struct {
    registry: TypeRegistry,
    expr_types: std.AutoHashMap(*const ast.Expr, *const Type),
    var_decls: std.AutoHashMap(*const ast.Stmt, VarInfo),
    param_vars: std.AutoHashMap(*const ast.Param, VarInfo),
    ident_refs: std.AutoHashMap(*const ast.Expr, VarInfo),
    call_targets: std.AutoHashMap(*const ast.Expr, CallTarget),
    enum_unit_vals: std.AutoHashMap(*const ast.Expr, EnumVariantRef),
    match_arm_bindings: std.AutoHashMap(*const ast.MatchArm, []const VarInfo),
    all_vars: std.AutoHashMap(types_mod.VarId, VarInfo),

    pub fn init(arena: std.mem.Allocator) !TypedProgram {
        return .{
            .registry = try TypeRegistry.init(arena),
            .expr_types = std.AutoHashMap(*const ast.Expr, *const Type).init(arena),
            .var_decls = std.AutoHashMap(*const ast.Stmt, VarInfo).init(arena),
            .param_vars = std.AutoHashMap(*const ast.Param, VarInfo).init(arena),
            .ident_refs = std.AutoHashMap(*const ast.Expr, VarInfo).init(arena),
            .call_targets = std.AutoHashMap(*const ast.Expr, CallTarget).init(arena),
            .enum_unit_vals = std.AutoHashMap(*const ast.Expr, EnumVariantRef).init(arena),
            .match_arm_bindings = std.AutoHashMap(*const ast.MatchArm, []const VarInfo).init(arena),
            .all_vars = std.AutoHashMap(types_mod.VarId, VarInfo).init(arena),
        };
    }

    pub fn getExprType(self: *const TypedProgram, expr: *const ast.Expr) *const Type {
        return self.expr_types.get(expr) orelse self.registry.t_error;
    }
};

pub const CheckerOptions = struct {
    warn_implicit_default: bool = false,
};

pub const Checker = struct {
    arena: std.mem.Allocator,
    diags: *Diagnostics,
    typed: TypedProgram,
    symbols: SymbolTable,
    options: CheckerOptions,
    current_fn_ret: ?*const Type = null,

    pub fn init(arena: std.mem.Allocator, diags: *Diagnostics, options: CheckerOptions) !Checker {
        return .{
            .arena = arena,
            .diags = diags,
            .typed = try TypedProgram.init(arena),
            .symbols = SymbolTable.init(arena),
            .options = options,
        };
    }

    pub fn deinit(self: *Checker) void {
        self.symbols.deinit();
    }

    pub fn check(self: *Checker, program: *const ast.Program) !void {
        // Pass 1a: Register struct and enum names first so fields/signatures can reference them in any order.
        for (program.decls) |*decl| {
            switch (decl.kind) {
                .struct_decl => |*s| {
                    if (self.typed.registry.struct_by_name.contains(s.name)) {
                        self.diags.reportError(s.span, "duplicate struct definition '{s}'", .{s.name});
                        continue;
                    }
                    const id: StructId = @intCast(self.typed.registry.structs.items.len);
                    try self.typed.registry.structs.append(self.arena, .{
                        .id = id,
                        .name = s.name,
                        .fields = &.{},
                        .span = s.span,
                    });
                    try self.typed.registry.struct_by_name.put(s.name, id);
                },
                .enum_decl => |*e| {
                    if (self.typed.registry.enum_by_name.contains(e.name)) {
                        self.diags.reportError(e.span, "duplicate enum definition '{s}'", .{e.name});
                        continue;
                    }
                    const id: EnumId = @intCast(self.typed.registry.enums.items.len);
                    try self.typed.registry.enums.append(self.arena, .{
                        .id = id,
                        .name = e.name,
                        .variants = &.{},
                        .default_variant = null,
                        .span = e.span,
                    });
                    try self.typed.registry.enum_by_name.put(e.name, id);
                },
                .fn_decl => {},
            }
        }

        // Pass 1b: Resolve struct fields, enum variants, and function signatures.
        for (program.decls) |*decl| {
            switch (decl.kind) {
                .struct_decl => |*s| {
                    const id = self.typed.registry.struct_by_name.get(s.name) orelse continue;
                    var fields: std.ArrayList(types_mod.StructFieldDef) = .empty;
                    for (s.fields) |f| {
                        const ty = try self.resolveTypeExpr(f.type_expr);
                        if (f.default_value) |dv| {
                            const dv_ty = try self.checkExpr(dv, ty);
                            if (!Type.eql(dv_ty, ty)) {
                                self.diags.reportError(dv.span, "default value type mismatch for field '{s}'", .{f.name});
                            }
                        }
                        try fields.append(self.arena, .{
                            .name = f.name,
                            .ty = ty,
                            .default_expr = f.default_value,
                            .span = f.span,
                        });
                    }
                    self.typed.registry.structs.items[id].fields = try fields.toOwnedSlice(self.arena);
                },
                .enum_decl => |*e| {
                    const id = self.typed.registry.enum_by_name.get(e.name) orelse continue;
                    var variants: std.ArrayList(types_mod.EnumVariantDef) = .empty;
                    var default_idx: ?usize = null;
                    for (e.variants, 0..) |v, idx| {
                        var is_default = false;
                        if (v.attr) |attr_name| {
                            if (std.mem.eql(u8, attr_name, "default")) {
                                if (default_idx != null) {
                                    self.diags.reportError(v.span, "enum '{s}' has multiple @default variants", .{e.name});
                                } else {
                                    is_default = true;
                                    default_idx = idx;
                                }
                            } else {
                                self.diags.reportError(v.span, "unknown attribute '@{s}'", .{attr_name});
                            }
                        }
                        var payload_types: std.ArrayList(*const Type) = .empty;
                        switch (v.payload) {
                            .unit => {},
                            .tuple => |ts| {
                                for (ts) |te| {
                                    try payload_types.append(self.arena, try self.resolveTypeExpr(te));
                                }
                            },
                            .struct_fields => |fs| {
                                for (fs) |f| {
                                    try payload_types.append(self.arena, try self.resolveTypeExpr(f.type_expr));
                                }
                            },
                        }
                        try variants.append(self.arena, .{
                            .name = v.name,
                            .is_default = is_default,
                            .payload_types = try payload_types.toOwnedSlice(self.arena),
                            .span = v.span,
                        });
                    }
                    self.typed.registry.enums.items[id].variants = try variants.toOwnedSlice(self.arena);
                    self.typed.registry.enums.items[id].default_variant = default_idx;
                },
                .fn_decl => |*f| {
                    if (self.typed.registry.fns.contains(f.name)) {
                        self.diags.reportError(f.span, "duplicate function definition '{s}'", .{f.name});
                        continue;
                    }
                    var params: std.ArrayList(types_mod.FnParamDef) = .empty;
                    for (f.params) |p| {
                        const ty = try self.resolveTypeExpr(p.type_expr);
                        try params.append(self.arena, .{
                            .mode = p.mode,
                            .name = p.name,
                            .ty = ty,
                            .span = p.span,
                        });
                    }
                    const ret_ty = if (f.return_type) |rt|
                        try self.resolveTypeExpr(rt)
                    else
                        self.typed.registry.t_void;
                    try self.typed.registry.fns.put(f.name, .{
                        .name = f.name,
                        .params = try params.toOwnedSlice(self.arena),
                        .return_type = ret_ty,
                        .span = f.span,
                        .decl = f,
                    });
                },
            }
        }

        // Pass 2: Type-check all function bodies.
        for (program.decls) |*decl| {
            if (decl.kind == .fn_decl) {
                try self.checkFnDecl(&decl.kind.fn_decl);
            }
        }
    }

    fn resolveTypeExpr(self: *Checker, te: *const ast.TypeExpr) !*const Type {
        if (te.path.len == 1) {
            const name = te.path[0];
            if (std.mem.eql(u8, name, "void")) return self.typed.registry.t_void;
            if (std.mem.eql(u8, name, "bool")) return self.typed.registry.t_bool;
            if (std.mem.eql(u8, name, "char")) return self.typed.registry.t_char;
            if (std.mem.eql(u8, name, "string") or std.mem.eql(u8, name, "String")) return self.typed.registry.t_string;
            if (std.mem.eql(u8, name, "int") or std.mem.eql(u8, name, "i64")) return self.typed.registry.t_i64;
            if (std.mem.eql(u8, name, "i8")) return self.typed.registry.t_i8;
            if (std.mem.eql(u8, name, "i16")) return self.typed.registry.t_i16;
            if (std.mem.eql(u8, name, "i32")) return self.typed.registry.t_i32;
            if (std.mem.eql(u8, name, "u8")) return self.typed.registry.t_u8;
            if (std.mem.eql(u8, name, "u16")) return self.typed.registry.t_u16;
            if (std.mem.eql(u8, name, "u32")) return self.typed.registry.t_u32;
            if (std.mem.eql(u8, name, "u64")) return self.typed.registry.t_u64;
            if (std.mem.eql(u8, name, "f32")) return self.typed.registry.t_f32;
            if (std.mem.eql(u8, name, "f64")) return self.typed.registry.t_f64;
            if (std.mem.eql(u8, name, "File")) return self.typed.registry.t_file;
            if (std.mem.eql(u8, name, "Cmd")) return self.typed.registry.t_cmd;
            if (std.mem.eql(u8, name, "CmdOutput")) return self.typed.registry.t_cmd_output;

            if (std.mem.eql(u8, name, "List")) {
                if (te.type_args.len != 1) {
                    self.diags.reportError(te.span, "List<T> expects 1 type argument, found {d}", .{te.type_args.len});
                    return self.typed.registry.t_error;
                }
                const elem = try self.resolveTypeExpr(te.type_args[0]);
                return try self.typed.registry.makeList(elem);
            }
            if (std.mem.eql(u8, name, "Option")) {
                if (te.type_args.len != 1) {
                    self.diags.reportError(te.span, "Option<T> expects 1 type argument, found {d}", .{te.type_args.len});
                    return self.typed.registry.t_error;
                }
                const inner = try self.resolveTypeExpr(te.type_args[0]);
                return try self.typed.registry.makeOption(inner);
            }
            if (std.mem.eql(u8, name, "Result")) {
                if (te.type_args.len != 2) {
                    self.diags.reportError(te.span, "Result<T, E> expects 2 type arguments, found {d}", .{te.type_args.len});
                    return self.typed.registry.t_error;
                }
                const ok = try self.resolveTypeExpr(te.type_args[0]);
                const err = try self.resolveTypeExpr(te.type_args[1]);
                return try self.typed.registry.makeResult(ok, err);
            }

            if (self.typed.registry.struct_by_name.get(name)) |sid| {
                return try self.typed.registry.makeStructType(sid);
            }
            if (self.typed.registry.enum_by_name.get(name)) |eid| {
                return try self.typed.registry.makeEnumType(eid);
            }
        }

        self.diags.reportError(te.span, "unknown type '{s}'", .{te.path[0]});
        return self.typed.registry.t_error;
    }

    fn checkFnDecl(self: *Checker, f: *const ast.FnDecl) !void {
        const fn_def = self.typed.registry.fns.get(f.name) orelse return;
        const prev_ret = self.current_fn_ret;
        self.current_fn_ret = fn_def.return_type;
        defer self.current_fn_ret = prev_ret;

        try self.symbols.pushScope();
        defer self.symbols.popScope();

        for (f.params, fn_def.params) |*param_ast, param_def| {
            const is_mut = (param_def.mode == .inout or param_def.mode == .move);
            const vinfo = try self.symbols.define(
                param_def.name,
                param_def.ty,
                is_mut,
                param_def.mode,
                false,
                param_def.span,
            );
            try self.typed.param_vars.put(param_ast, vinfo);
            try self.typed.all_vars.put(vinfo.id, vinfo);
        }

        try self.checkBlock(&f.body);
    }

    fn checkBlock(self: *Checker, block: *const ast.Block) !void {
        try self.symbols.pushScope();
        defer self.symbols.popScope();

        for (block.stmts) |stmt| {
            try self.checkStmt(stmt);
        }
    }

    fn checkStmt(self: *Checker, stmt: *const ast.Stmt) anyerror!void {
        switch (stmt.kind) {
            .var_decl => |vd| {
                const expected: ?*const Type = if (vd.type_expr) |te|
                    try self.resolveTypeExpr(te)
                else
                    null;

                const init_ty = try self.checkExpr(vd.init, expected);
                const final_ty = expected orelse init_ty;

                if (expected) |exp| {
                    if (!Type.eql(exp, init_ty)) {
                        const exp_s = try self.typed.registry.formatType(exp, self.arena);
                        const got_s = try self.typed.registry.formatType(init_ty, self.arena);
                        self.diags.reportError(vd.init.span, "type mismatch in declaration of '{s}': expected {s}, found {s}", .{ vd.name, exp_s, got_s });
                    }
                } else if (final_ty.* == .void_t) {
                    self.diags.reportError(vd.init.span, "cannot assign void expression to variable '{s}'", .{vd.name});
                }

                const vinfo = try self.symbols.define(vd.name, final_ty, vd.is_mut, null, false, stmt.span);
                try self.typed.var_decls.put(stmt, vinfo);
                try self.typed.all_vars.put(vinfo.id, vinfo);
            },
            .return_stmt => |rs| {
                const expected = self.current_fn_ret orelse self.typed.registry.t_void;
                if (rs.value) |val| {
                    const got = try self.checkExpr(val, expected);
                    if (!Type.eql(expected, got)) {
                        const exp_s = try self.typed.registry.formatType(expected, self.arena);
                        const got_s = try self.typed.registry.formatType(got, self.arena);
                        self.diags.reportError(val.span, "return type mismatch: expected {s}, found {s}", .{ exp_s, got_s });
                    }
                } else {
                    if (expected.* != .void_t and expected.* != .error_t) {
                        const exp_s = try self.typed.registry.formatType(expected, self.arena);
                        self.diags.reportError(stmt.span, "missing return value: expected {s}", .{exp_s});
                    }
                }
            },
            .if_stmt => |ifs| {
                const cond_ty = try self.checkExpr(ifs.cond, self.typed.registry.t_bool);
                if (cond_ty.* != .bool_t and cond_ty.* != .error_t) {
                    self.diags.reportError(ifs.cond.span, "'if' condition must be bool", .{});
                }
                try self.checkBlock(&ifs.then_block);
                if (ifs.else_branch) |eb| {
                    switch (eb) {
                        .block => |*b| try self.checkBlock(b),
                        .else_if => |elif| try self.checkStmt(elif),
                    }
                }
            },
            .while_stmt => |ws| {
                const cond_ty = try self.checkExpr(ws.cond, self.typed.registry.t_bool);
                if (cond_ty.* != .bool_t and cond_ty.* != .error_t) {
                    self.diags.reportError(ws.cond.span, "'while' condition must be bool", .{});
                }
                try self.checkBlock(&ws.body);
            },
            .for_stmt => |fs| {
                const iter_ty = try self.checkExpr(fs.iterable, null);
                var elem_ty: *const Type = self.typed.registry.t_error;
                if (iter_ty.* == .list_t) {
                    elem_ty = iter_ty.list_t;
                } else if (iter_ty.* != .error_t) {
                    self.diags.reportError(fs.iterable.span, "'for' loop requires a List<T>", .{});
                }
                if (fs.is_inout) {
                    self.checkMutableLvalue(fs.iterable, "cannot iterate 'for inout' over immutable binding");
                }
                try self.symbols.pushScope();
                defer self.symbols.popScope();

                const vinfo = try self.symbols.define(fs.binding, elem_ty, fs.is_inout, null, fs.is_inout, stmt.span);
                try self.typed.var_decls.put(stmt, vinfo);
                try self.typed.all_vars.put(vinfo.id, vinfo);
                for (fs.body.stmts) |s| {
                    try self.checkStmt(s);
                }
            },
            .match_stmt => |ms| {
                try self.checkMatchStmt(&ms, stmt.span);
            },
            .assign_stmt => |as| {
                const target_ty = try self.checkExpr(as.target, null);
                self.checkMutableLvalue(as.target, "cannot mutate immutable 'let' variable");
                const val_ty = try self.checkExpr(as.value, target_ty);

                if (as.op != .assign) {
                    if (!target_ty.isNumeric() and target_ty.* != .error_t) {
                        self.diags.reportError(as.target.span, "compound assignment requires numeric type", .{});
                    }
                }
                if (!Type.eql(target_ty, val_ty)) {
                    const exp_s = try self.typed.registry.formatType(target_ty, self.arena);
                    const got_s = try self.typed.registry.formatType(val_ty, self.arena);
                    self.diags.reportError(as.value.span, "assignment type mismatch: expected {s}, found {s}", .{ exp_s, got_s });
                }
            },
            .expr_stmt => |e| {
                _ = try self.checkExpr(e, null);
            },
        }
    }

    fn checkMatchStmt(self: *Checker, ms: *const ast.Stmt.MatchStmt, span: Span) !void {
        const scrut_ty = try self.checkExpr(ms.scrutinee, null);

        var has_wildcard = false;
        var covered_variants = std.StringHashMap(void).init(self.arena);
        var covered_true = false;
        var covered_false = false;

        for (ms.arms) |*arm| {
            try self.symbols.pushScope();
            defer self.symbols.popScope();

            var bindings: std.ArrayList(VarInfo) = .empty;

            switch (arm.pattern.kind) {
                .wildcard => {
                    has_wildcard = true;
                },
                .bool_lit => |b| {
                    if (scrut_ty.* != .bool_t and scrut_ty.* != .error_t) {
                        self.diags.reportError(arm.pattern.span, "boolean pattern does not match scrutinee type", .{});
                    }
                    if (b) covered_true = true else covered_false = true;
                },
                .int_lit => {
                    if (!scrut_ty.isInt() and scrut_ty.* != .error_t) {
                        self.diags.reportError(arm.pattern.span, "integer pattern does not match scrutinee type", .{});
                    }
                },
                .float_lit => {
                    if (scrut_ty.* != .float_t and scrut_ty.* != .error_t) {
                        self.diags.reportError(arm.pattern.span, "float pattern does not match scrutinee type", .{});
                    }
                },
                .string_lit => {
                    if (scrut_ty.* != .string_t and scrut_ty.* != .error_t) {
                        self.diags.reportError(arm.pattern.span, "string pattern does not match scrutinee type", .{});
                    }
                },
                .char_lit => {
                    if (scrut_ty.* != .char_t and scrut_ty.* != .error_t) {
                        self.diags.reportError(arm.pattern.span, "char pattern does not match scrutinee type", .{});
                    }
                },
                .path => |pp| {
                    const vname = pp.path[pp.path.len - 1];
                    switch (scrut_ty.*) {
                        .option_t => |inner| {
                            if (std.mem.eql(u8, vname, "Some")) {
                                try covered_variants.put("Some", {});
                                if (pp.bindings.len != 1) {
                                    self.diags.reportError(arm.pattern.span, "Some(...) expects 1 binding", .{});
                                } else {
                                    const bi = try self.symbols.define(pp.bindings[0], inner, false, null, false, arm.pattern.span);
                                    try bindings.append(self.arena, bi);
                                    try self.typed.all_vars.put(bi.id, bi);
                                }
                            } else if (std.mem.eql(u8, vname, "None")) {
                                try covered_variants.put("None", {});
                                if (pp.bindings.len != 0) {
                                    self.diags.reportError(arm.pattern.span, "None takes no bindings", .{});
                                }
                            } else {
                                self.diags.reportError(arm.pattern.span, "unknown Option variant '{s}'", .{vname});
                            }
                        },
                        .result_t => |r| {
                            if (std.mem.eql(u8, vname, "Ok")) {
                                try covered_variants.put("Ok", {});
                                if (pp.bindings.len != 1) {
                                    self.diags.reportError(arm.pattern.span, "Ok(...) expects 1 binding", .{});
                                } else {
                                    const bi = try self.symbols.define(pp.bindings[0], r.ok, false, null, false, arm.pattern.span);
                                    try bindings.append(self.arena, bi);
                                    try self.typed.all_vars.put(bi.id, bi);
                                }
                            } else if (std.mem.eql(u8, vname, "Err")) {
                                try covered_variants.put("Err", {});
                                if (pp.bindings.len != 1) {
                                    self.diags.reportError(arm.pattern.span, "Err(...) expects 1 binding", .{});
                                } else {
                                    const bi = try self.symbols.define(pp.bindings[0], r.err, false, null, false, arm.pattern.span);
                                    try bindings.append(self.arena, bi);
                                    try self.typed.all_vars.put(bi.id, bi);
                                }
                            } else {
                                self.diags.reportError(arm.pattern.span, "unknown Result variant '{s}'", .{vname});
                            }
                        },
                        .enum_t => |eid| {
                            const edef = self.typed.registry.enums.items[eid];
                            if (pp.path.len == 2 and !std.mem.eql(u8, pp.path[0], edef.name)) {
                                self.diags.reportError(arm.pattern.span, "pattern enum '{s}' does not match '{s}'", .{ pp.path[0], edef.name });
                            }
                            var found: ?types_mod.EnumVariantDef = null;
                            for (edef.variants) |v| {
                                if (std.mem.eql(u8, v.name, vname)) {
                                    found = v;
                                    break;
                                }
                            }
                            if (found) |v| {
                                try covered_variants.put(v.name, {});
                                if (pp.bindings.len != v.payload_types.len) {
                                    self.diags.reportError(arm.pattern.span, "variant '{s}' expects {d} binding(s), found {d}", .{ v.name, v.payload_types.len, pp.bindings.len });
                                } else {
                                    for (pp.bindings, v.payload_types) |bname, bty| {
                                        const bi = try self.symbols.define(bname, bty, false, null, false, arm.pattern.span);
                                        try bindings.append(self.arena, bi);
                                        try self.typed.all_vars.put(bi.id, bi);
                                    }
                                }
                            } else {
                                self.diags.reportError(arm.pattern.span, "enum '{s}' has no variant '{s}'", .{ edef.name, vname });
                            }
                        },
                        .error_t => {},
                        else => {
                            self.diags.reportError(arm.pattern.span, "pattern '{s}' cannot match non-enum type", .{vname});
                        },
                    }
                },
            }

            try self.typed.match_arm_bindings.put(arm, try bindings.toOwnedSlice(self.arena));

            switch (arm.body) {
                .expr => |e| {
                    _ = try self.checkExpr(e, null);
                },
                .block => |*b| {
                    for (b.stmts) |s| try self.checkStmt(s);
                },
            }
        }

        // Enforce exhaustiveness!
        if (!has_wildcard) {
            switch (scrut_ty.*) {
                .enum_t => |eid| {
                    const edef = self.typed.registry.enums.items[eid];
                    for (edef.variants) |v| {
                        if (!covered_variants.contains(v.name)) {
                            self.diags.reportError(span, "non-exhaustive match on enum '{s}': missing variant '{s}'", .{ edef.name, v.name });
                        }
                    }
                },
                .option_t => {
                    if (!covered_variants.contains("Some")) {
                        self.diags.reportError(span, "non-exhaustive match on Option: missing 'Some'", .{});
                    }
                    if (!covered_variants.contains("None")) {
                        self.diags.reportError(span, "non-exhaustive match on Option: missing 'None'", .{});
                    }
                },
                .result_t => {
                    if (!covered_variants.contains("Ok")) {
                        self.diags.reportError(span, "non-exhaustive match on Result: missing 'Ok'", .{});
                    }
                    if (!covered_variants.contains("Err")) {
                        self.diags.reportError(span, "non-exhaustive match on Result: missing 'Err'", .{});
                    }
                },
                .bool_t => {
                    if (!covered_true or !covered_false) {
                        self.diags.reportError(span, "non-exhaustive match on bool: missing '{s}'", .{if (!covered_true) "true" else "false"});
                    }
                },
                .error_t => {},
                else => {
                    self.diags.reportError(span, "non-exhaustive match: add a wildcard '_' arm", .{});
                },
            }
        }
    }

    fn checkExpr(self: *Checker, expr: *const ast.Expr, expected: ?*const Type) anyerror!*const Type {
        const ty = try self.checkExprInner(expr, expected);
        try self.typed.expr_types.put(expr, ty);
        return ty;
    }

    fn checkExprInner(self: *Checker, expr: *const ast.Expr, expected: ?*const Type) anyerror!*const Type {
        switch (expr.kind) {
            .int_lit => {
                if (expected) |exp| {
                    if (exp.* == .int_t) return exp;
                }
                return self.typed.registry.t_i64;
            },
            .float_lit => {
                if (expected) |exp| {
                    if (exp.* == .float_t) return exp;
                }
                return self.typed.registry.t_f64;
            },
            .string_lit => return self.typed.registry.t_string,
            .char_lit => return self.typed.registry.t_char,
            .bool_lit => return self.typed.registry.t_bool,
            .path => |segs| {
                if (segs.len == 1) {
                    const name = segs[0];
                    if (std.mem.eql(u8, name, "None")) {
                        const opt_ty = if (expected != null and expected.?.* == .option_t)
                            expected.?
                        else
                            try self.typed.registry.makeOption(self.typed.registry.t_error);
                        try self.typed.enum_unit_vals.put(expr, .{
                            .enum_id = null,
                            .variant_name = "None",
                            .variant_index = 1,
                        });
                        return opt_ty;
                    }
                    if (self.symbols.lookup(name)) |vinfo| {
                        try self.typed.ident_refs.put(expr, vinfo);
                        return vinfo.ty;
                    }
                    self.diags.reportError(expr.span, "undefined identifier '{s}'", .{name});
                    return self.typed.registry.t_error;
                } else if (segs.len == 2) {
                    const type_name = segs[0];
                    const member = segs[1];
                    if (self.typed.registry.enum_by_name.get(type_name)) |eid| {
                        const edef = self.typed.registry.enums.items[eid];
                        for (edef.variants, 0..) |v, idx| {
                            if (std.mem.eql(u8, v.name, member)) {
                                if (v.payload_types.len != 0) {
                                    self.diags.reportError(expr.span, "enum variant '{s}::{s}' requires arguments", .{ type_name, member });
                                }
                                try self.typed.enum_unit_vals.put(expr, .{
                                    .enum_id = eid,
                                    .variant_name = v.name,
                                    .variant_index = idx,
                                });
                                return try self.typed.registry.makeEnumType(eid);
                            }
                        }
                        self.diags.reportError(expr.span, "enum '{s}' has no variant '{s}'", .{ type_name, member });
                        return self.typed.registry.t_error;
                    }
                    self.diags.reportError(expr.span, "unknown path '{s}::{s}'", .{ type_name, member });
                    return self.typed.registry.t_error;
                }
                self.diags.reportError(expr.span, "unsupported path expression", .{});
                return self.typed.registry.t_error;
            },
            .struct_init => |si| {
                const sname = si.path[si.path.len - 1];
                const sid = self.typed.registry.struct_by_name.get(sname) orelse {
                    self.diags.reportError(expr.span, "unknown struct '{s}'", .{sname});
                    return self.typed.registry.t_error;
                };
                const sdef = self.typed.registry.structs.items[sid];
                var seen = std.StringHashMap(void).init(self.arena);

                for (si.fields) |fi| {
                    var found: ?types_mod.StructFieldDef = null;
                    for (sdef.fields) |sf| {
                        if (std.mem.eql(u8, sf.name, fi.name)) {
                            found = sf;
                            break;
                        }
                    }
                    if (found) |sf| {
                        try seen.put(fi.name, {});
                        const vty = try self.checkExpr(fi.value, sf.ty);
                        if (!Type.eql(sf.ty, vty)) {
                            self.diags.reportError(fi.value.span, "type mismatch for field '{s}' in struct '{s}'", .{ fi.name, sname });
                        }
                    } else {
                        self.diags.reportError(fi.span, "struct '{s}' has no field '{s}'", .{ sname, fi.name });
                    }
                }

                for (sdef.fields) |sf| {
                    if (!seen.contains(sf.name)) {
                        if (sf.default_expr == null and !self.typed.registry.hasDefault(sf.ty)) {
                            self.diags.reportError(expr.span, "missing field '{s}' in struct '{s}' (type has no default value)", .{ sf.name, sname });
                        } else if (self.options.warn_implicit_default) {
                            self.diags.reportWarning(expr.span, "field '{s}' of struct '{s}' omitted; relying on implicit default", .{ sf.name, sname });
                        }
                    }
                }

                return try self.typed.registry.makeStructType(sid);
            },
            .list_lit => |elems| {
                var elem_expected: ?*const Type = null;
                if (expected) |exp| {
                    if (exp.* == .list_t) elem_expected = exp.list_t;
                }
                if (elems.len == 0) {
                    if (elem_expected) |ee| {
                        return try self.typed.registry.makeList(ee);
                    }
                    self.diags.reportError(expr.span, "cannot infer element type of empty list literal; add a type annotation", .{});
                    return self.typed.registry.t_error;
                }
                const first_ty = try self.checkExpr(elems[0], elem_expected);
                const unified_elem = elem_expected orelse first_ty;
                for (elems[1..]) |e| {
                    const ety = try self.checkExpr(e, unified_elem);
                    if (!Type.eql(unified_elem, ety)) {
                        self.diags.reportError(e.span, "list literal element type mismatch", .{});
                    }
                }
                return try self.typed.registry.makeList(unified_elem);
            },
            .call => |c| {
                return try self.checkCall(expr, c.callee, c.args, expected);
            },
            .field_access => |fa| {
                const obj_ty = try self.checkExpr(fa.object, null);
                switch (obj_ty.*) {
                    .struct_t => |sid| {
                        const sdef = self.typed.registry.structs.items[sid];
                        for (sdef.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, fa.field)) {
                                return sf.ty;
                            }
                        }
                        self.diags.reportError(expr.span, "struct '{s}' has no field '{s}'", .{ sdef.name, fa.field });
                        return self.typed.registry.t_error;
                    },
                    .cmd_output_t => {
                        if (std.mem.eql(u8, fa.field, "stdout") or std.mem.eql(u8, fa.field, "stderr")) {
                            return self.typed.registry.t_string;
                        }
                        if (std.mem.eql(u8, fa.field, "status")) {
                            return self.typed.registry.t_i64;
                        }
                        self.diags.reportError(expr.span, "CmdOutput has no field '{s}'", .{fa.field});
                        return self.typed.registry.t_error;
                    },
                    .error_t => return self.typed.registry.t_error,
                    else => {
                        self.diags.reportError(expr.span, "cannot access field '{s}' on this type", .{fa.field});
                        return self.typed.registry.t_error;
                    },
                }
            },
            .index => |ix| {
                const obj_ty = try self.checkExpr(ix.object, null);
                const idx_ty = try self.checkExpr(ix.index, self.typed.registry.t_i64);
                if (!idx_ty.isInt() and idx_ty.* != .error_t) {
                    self.diags.reportError(ix.index.span, "index must be an integer", .{});
                }
                if (obj_ty.* == .list_t) {
                    return obj_ty.list_t;
                }
                if (obj_ty.* != .error_t) {
                    self.diags.reportError(ix.object.span, "indexing is only supported on List<T>", .{});
                }
                return self.typed.registry.t_error;
            },
            .try_expr => |inner| {
                const inner_ty = try self.checkExpr(inner, null);
                const fn_ret = self.current_fn_ret orelse self.typed.registry.t_void;
                switch (inner_ty.*) {
                    .result_t => |r| {
                        if (fn_ret.* != .result_t) {
                            self.diags.reportError(expr.span, "'?' on Result can only be used inside a function returning Result", .{});
                            return r.ok;
                        }
                        if (!Type.eql(r.err, fn_ret.result_t.err)) {
                            self.diags.reportError(expr.span, "'?' error type does not match enclosing function Result error type", .{});
                        }
                        return r.ok;
                    },
                    .option_t => |o| {
                        if (fn_ret.* != .option_t) {
                            self.diags.reportError(expr.span, "'?' on Option can only be used inside a function returning Option", .{});
                        }
                        return o;
                    },
                    .error_t => return self.typed.registry.t_error,
                    else => {
                        self.diags.reportError(expr.span, "'?' operator requires Result or Option", .{});
                        return self.typed.registry.t_error;
                    },
                }
            },
            .unary => |u| {
                const op_ty = try self.checkExpr(u.operand, expected);
                switch (u.op) {
                    .neg => {
                        if (!op_ty.isNumeric() and op_ty.* != .error_t) {
                            self.diags.reportError(expr.span, "unary '-' requires numeric operand", .{});
                        }
                        return op_ty;
                    },
                    .not => {
                        if (op_ty.* != .bool_t and op_ty.* != .error_t) {
                            self.diags.reportError(expr.span, "unary '!' requires bool operand", .{});
                        }
                        return self.typed.registry.t_bool;
                    },
                }
            },
            .binary => |b| {
                const lt = try self.checkExpr(b.left, null);
                const rt = try self.checkExpr(b.right, lt);
                switch (b.op) {
                    .add => {
                        if (lt.* == .string_t and rt.* == .string_t) return self.typed.registry.t_string;
                        if (!lt.isNumeric() and lt.* != .error_t) {
                            self.diags.reportError(expr.span, "'+' requires numeric or string operands", .{});
                        } else if (!Type.eql(lt, rt)) {
                            self.diags.reportError(expr.span, "operand type mismatch for '+'", .{});
                        }
                        return lt;
                    },
                    .sub, .mul, .div, .mod => {
                        if (!lt.isNumeric() and lt.* != .error_t) {
                            self.diags.reportError(expr.span, "arithmetic operator requires numeric operands", .{});
                        } else if (!Type.eql(lt, rt)) {
                            self.diags.reportError(expr.span, "operand type mismatch in arithmetic expression", .{});
                        }
                        return lt;
                    },
                    .lt, .lt_eq, .gt, .gt_eq => {
                        if (!lt.isNumeric() and lt.* != .error_t) {
                            self.diags.reportError(expr.span, "comparison operator requires numeric operands", .{});
                        } else if (!Type.eql(lt, rt)) {
                            self.diags.reportError(expr.span, "operand type mismatch in comparison", .{});
                        }
                        return self.typed.registry.t_bool;
                    },
                    .eq, .neq => {
                        if (!Type.eql(lt, rt)) {
                            self.diags.reportError(expr.span, "operand type mismatch in equality check", .{});
                        }
                        return self.typed.registry.t_bool;
                    },
                    .and_op, .or_op => {
                        if ((lt.* != .bool_t and lt.* != .error_t) or (rt.* != .bool_t and rt.* != .error_t)) {
                            self.diags.reportError(expr.span, "logical operator requires bool operands", .{});
                        }
                        return self.typed.registry.t_bool;
                    },
                }
            },
        }
    }

    fn checkCall(
        self: *Checker,
        call_expr: *const ast.Expr,
        callee: *const ast.Expr,
        args: []const ast.CallArg,
        expected: ?*const Type,
    ) !*const Type {
        // Case 1: Method call `obj.method(args...)`
        if (callee.kind == .field_access) {
            const fa = callee.kind.field_access;
            const obj_ty = try self.checkExpr(fa.object, null);
            return try self.checkMethodCall(call_expr, fa.object, obj_ty, fa.field, args);
        }

        // Case 2: Path call (`foo(...)`, `Some(...)`, `Ok(...)`, `Err(...)`, `File::read_text(...)`, `Enum::Variant(...)`, `Type::default()`)
        if (callee.kind == .path) {
            const segs = callee.kind.path;
            if (segs.len == 1) {
                const name = segs[0];

                if (std.mem.eql(u8, name, "print")) {
                    for (args) |arg| {
                        if (arg.mode != .let) {
                            self.diags.reportError(arg.span, "print() arguments are read-only borrows; omit 'inout'/'move'", .{});
                        }
                        _ = try self.checkExpr(arg.expr, null);
                    }
                    try self.typed.call_targets.put(call_expr, .builtin_print);
                    return self.typed.registry.t_void;
                }

                if (std.mem.eql(u8, name, "cmd")) {
                    if (args.len != 2) {
                        self.diags.reportError(call_expr.span, "cmd(prog, args) expects 2 arguments", .{});
                        return self.typed.registry.t_cmd;
                    }
                    const pty = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                    if (pty.* != .string_t and pty.* != .error_t) {
                        self.diags.reportError(args[0].span, "cmd() first argument must be string", .{});
                    }
                    const str_list = try self.typed.registry.makeList(self.typed.registry.t_string);
                    const aty = try self.checkExpr(args[1].expr, str_list);
                    if (!Type.eql(aty, str_list)) {
                        self.diags.reportError(args[1].span, "cmd() second argument must be List<string>", .{});
                    }
                    try self.typed.call_targets.put(call_expr, .builtin_cmd);
                    return self.typed.registry.t_cmd;
                }

                if (std.mem.eql(u8, name, "Some")) {
                    if (args.len != 1) {
                        self.diags.reportError(call_expr.span, "Some(v) expects 1 argument", .{});
                        return self.typed.registry.t_error;
                    }
                    const inner_exp = if (expected != null and expected.?.* == .option_t) expected.?.option_t else null;
                    const vty = try self.checkExpr(args[0].expr, inner_exp);
                    const opt_ty = try self.typed.registry.makeOption(inner_exp orelse vty);
                    try self.typed.call_targets.put(call_expr, .{ .option_some = opt_ty });
                    return opt_ty;
                }

                if (std.mem.eql(u8, name, "Ok")) {
                    const ok_exp = if (expected != null and expected.?.* == .result_t) expected.?.result_t.ok else null;
                    const err_ty = if (expected != null and expected.?.* == .result_t) expected.?.result_t.err else self.typed.registry.t_string;
                    if (args.len == 0) {
                        const res_ty = try self.typed.registry.makeResult(self.typed.registry.t_void, err_ty);
                        try self.typed.call_targets.put(call_expr, .{ .result_ok = res_ty });
                        return res_ty;
                    }
                    if (args.len != 1) {
                        self.diags.reportError(call_expr.span, "Ok(v) expects 0 or 1 argument", .{});
                        return self.typed.registry.t_error;
                    }
                    const vty = try self.checkExpr(args[0].expr, ok_exp);
                    const res_ty = try self.typed.registry.makeResult(ok_exp orelse vty, err_ty);
                    try self.typed.call_targets.put(call_expr, .{ .result_ok = res_ty });
                    return res_ty;
                }

                if (std.mem.eql(u8, name, "Err")) {
                    if (args.len != 1) {
                        self.diags.reportError(call_expr.span, "Err(e) expects 1 argument", .{});
                        return self.typed.registry.t_error;
                    }
                    const ok_ty = if (expected != null and expected.?.* == .result_t) expected.?.result_t.ok else self.typed.registry.t_void;
                    const err_exp = if (expected != null and expected.?.* == .result_t) expected.?.result_t.err else null;
                    const ety = try self.checkExpr(args[0].expr, err_exp);
                    const res_ty = try self.typed.registry.makeResult(ok_ty, err_exp orelse ety);
                    try self.typed.call_targets.put(call_expr, .{ .result_err = res_ty });
                    return res_ty;
                }

                // User-defined function call
                if (self.typed.registry.fns.get(name)) |fn_def| {
                    if (args.len != fn_def.params.len) {
                        self.diags.reportError(call_expr.span, "function '{s}' expects {d} argument(s), found {d}", .{ name, fn_def.params.len, args.len });
                    } else {
                        for (args, fn_def.params) |arg, param| {
                            const aty = try self.checkExpr(arg.expr, param.ty);
                            if (!Type.eql(param.ty, aty)) {
                                const exp_s = try self.typed.registry.formatType(param.ty, self.arena);
                                const got_s = try self.typed.registry.formatType(aty, self.arena);
                                self.diags.reportError(arg.span, "argument type mismatch for parameter '{s}': expected {s}, found {s}", .{ param.name, exp_s, got_s });
                            }
                            switch (param.mode) {
                                .let => {
                                    if (arg.mode != .let) {
                                        self.diags.reportError(arg.span, "parameter '{s}' is a read-only 'let' borrow; remove 'inout'/'move'", .{param.name});
                                    }
                                },
                                .inout => {
                                    if (arg.mode != .inout) {
                                        self.diags.reportError(arg.span, "parameter '{s}' requires 'inout' at call site", .{param.name});
                                    }
                                    self.checkMutableLvalue(arg.expr, "cannot pass immutable 'let' variable as 'inout'");
                                },
                                .move => {
                                    // Require explicit `move` when passing a named variable.
                                    if (arg.expr.kind == .path and arg.mode != .move) {
                                        self.diags.reportError(arg.span, "parameter '{s}' takes ownership; pass variable with 'move'", .{param.name});
                                    } else if (arg.mode == .inout) {
                                        self.diags.reportError(arg.span, "parameter '{s}' expects 'move', not 'inout'", .{param.name});
                                    }
                                },
                            }
                        }
                    }
                    try self.typed.call_targets.put(call_expr, .{ .user_fn = name });
                    return fn_def.return_type;
                }

                self.diags.reportError(callee.span, "undefined function '{s}'", .{name});
                return self.typed.registry.t_error;
            } else if (segs.len == 2) {
                const lhs = segs[0];
                const rhs = segs[1];

                // File::read_text / File::write_text
                if (std.mem.eql(u8, lhs, "File")) {
                    if (std.mem.eql(u8, rhs, "read_text")) {
                        if (args.len != 1) {
                            self.diags.reportError(call_expr.span, "File::read_text(path) expects 1 argument", .{});
                        } else {
                            const pty = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                            if (pty.* != .string_t and pty.* != .error_t) {
                                self.diags.reportError(args[0].span, "File::read_text path must be string", .{});
                            }
                        }
                        try self.typed.call_targets.put(call_expr, .builtin_file_read_text);
                        return try self.typed.registry.makeResult(self.typed.registry.t_string, self.typed.registry.t_string);
                    }
                    if (std.mem.eql(u8, rhs, "write_text")) {
                        if (args.len != 2) {
                            self.diags.reportError(call_expr.span, "File::write_text(path, content) expects 2 arguments", .{});
                        } else {
                            _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                            _ = try self.checkExpr(args[1].expr, self.typed.registry.t_string);
                        }
                        try self.typed.call_targets.put(call_expr, .builtin_file_write_text);
                        return try self.typed.registry.makeResult(self.typed.registry.t_void, self.typed.registry.t_string);
                    }
                }

                // Type::default()
                if (std.mem.eql(u8, rhs, "default") and args.len == 0) {
                    const fake_te = ast.TypeExpr{ .path = segs[0..1], .type_args = &.{}, .span = callee.span };
                    const target_ty = try self.resolveTypeExpr(&fake_te);
                    if (target_ty.* != .error_t and !self.typed.registry.hasDefault(target_ty)) {
                        self.diags.reportError(call_expr.span, "type '{s}' does not have a default value", .{lhs});
                    }
                    try self.typed.call_targets.put(call_expr, .{ .builtin_type_default = target_ty });
                    return target_ty;
                }

                // Enum::Variant(args...)
                if (self.typed.registry.enum_by_name.get(lhs)) |eid| {
                    const edef = self.typed.registry.enums.items[eid];
                    for (edef.variants, 0..) |v, idx| {
                        if (std.mem.eql(u8, v.name, rhs)) {
                            if (args.len != v.payload_types.len) {
                                self.diags.reportError(call_expr.span, "variant '{s}::{s}' expects {d} argument(s), found {d}", .{ lhs, rhs, v.payload_types.len, args.len });
                            } else {
                                for (args, v.payload_types) |arg, pty| {
                                    const aty = try self.checkExpr(arg.expr, pty);
                                    if (!Type.eql(pty, aty)) {
                                        self.diags.reportError(arg.span, "argument type mismatch for '{s}::{s}'", .{ lhs, rhs });
                                    }
                                }
                            }
                            try self.typed.call_targets.put(call_expr, .{ .enum_variant = .{
                                .enum_id = eid,
                                .variant_name = v.name,
                                .variant_index = idx,
                            } });
                            return try self.typed.registry.makeEnumType(eid);
                        }
                    }
                    self.diags.reportError(callee.span, "enum '{s}' has no variant '{s}'", .{ lhs, rhs });
                    return self.typed.registry.t_error;
                }
            }
        }

        self.diags.reportError(callee.span, "expression is not callable", .{});
        return self.typed.registry.t_error;
    }

    fn checkMethodCall(
        self: *Checker,
        call_expr: *const ast.Expr,
        receiver: *const ast.Expr,
        obj_ty: *const Type,
        method: []const u8,
        args: []const ast.CallArg,
    ) !*const Type {
        switch (obj_ty.*) {
            .list_t => |elem_ty| {
                if (std.mem.eql(u8, method, "push")) {
                    self.checkMutableLvalue(receiver, "cannot call '.push()' on immutable 'let' List");
                    if (args.len != 1) {
                        self.diags.reportError(call_expr.span, "List.push(item) expects 1 argument", .{});
                    } else {
                        const aty = try self.checkExpr(args[0].expr, elem_ty);
                        if (!Type.eql(elem_ty, aty)) {
                            self.diags.reportError(args[0].span, "List.push() element type mismatch", .{});
                        }
                    }
                    try self.typed.call_targets.put(call_expr, .{ .method = .list_push });
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, method, "len")) {
                    if (args.len != 0) self.diags.reportError(call_expr.span, "List.len() takes 0 arguments", .{});
                    try self.typed.call_targets.put(call_expr, .{ .method = .list_len });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "resize")) {
                    self.checkMutableLvalue(receiver, "cannot call '.resize()' on immutable 'let' List");
                    if (args.len != 1) {
                        self.diags.reportError(call_expr.span, "List.resize(new_len) expects 1 argument", .{});
                    } else {
                        const l = try self.checkExpr(args[0].expr, self.typed.registry.t_i64);
                        if (!l.isInt() and l.* != .error_t) {
                            self.diags.reportError(args[0].span, "List.resize() length must be an integer", .{});
                        }
                    }
                    try self.typed.call_targets.put(call_expr, .{ .method = .list_resize });
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, method, "clone")) {
                    if (args.len != 0) self.diags.reportError(call_expr.span, "List.clone() takes 0 arguments", .{});
                    try self.typed.call_targets.put(call_expr, .{ .method = .list_clone });
                    return obj_ty;
                }
            },
            .string_t => {
                if (std.mem.eql(u8, method, "clone")) {
                    if (args.len != 0) self.diags.reportError(call_expr.span, "string.clone() takes 0 arguments", .{});
                    try self.typed.call_targets.put(call_expr, .{ .method = .string_clone });
                    return self.typed.registry.t_string;
                }
                if (std.mem.eql(u8, method, "len")) {
                    if (args.len != 0) self.diags.reportError(call_expr.span, "string.len() takes 0 arguments", .{});
                    try self.typed.call_targets.put(call_expr, .{ .method = .string_len });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "trim")) {
                    if (args.len != 0) self.diags.reportError(call_expr.span, "string.trim() takes 0 arguments", .{});
                    try self.typed.call_targets.put(call_expr, .{ .method = .string_trim });
                    return self.typed.registry.t_string;
                }
            },
            .cmd_t => {
                if (std.mem.eql(u8, method, "pipe")) {
                    if (args.len != 1) {
                        self.diags.reportError(call_expr.span, "Cmd.pipe(other) expects 1 argument", .{});
                    } else {
                        const oty = try self.checkExpr(args[0].expr, self.typed.registry.t_cmd);
                        if (oty.* != .cmd_t and oty.* != .error_t) {
                            self.diags.reportError(args[0].span, "Cmd.pipe() argument must be Cmd", .{});
                        }
                    }
                    try self.typed.call_targets.put(call_expr, .{ .method = .cmd_pipe });
                    return self.typed.registry.t_cmd;
                }
                if (std.mem.eql(u8, method, "output")) {
                    if (args.len != 0) self.diags.reportError(call_expr.span, "Cmd.output() takes 0 arguments", .{});
                    try self.typed.call_targets.put(call_expr, .{ .method = .cmd_output });
                    return try self.typed.registry.makeResult(self.typed.registry.t_cmd_output, self.typed.registry.t_string);
                }
            },
            .struct_t, .enum_t, .cmd_output_t => {
                if (std.mem.eql(u8, method, "clone") and args.len == 0) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .value_clone });
                    return obj_ty;
                }
            },
            .error_t => return self.typed.registry.t_error,
            else => {},
        }

        self.diags.reportError(call_expr.span, "unknown method '.{s}()' on receiver type", .{method});
        return self.typed.registry.t_error;
    }

    fn checkMutableLvalue(self: *Checker, expr: *const ast.Expr, err_msg: []const u8) void {
        var cur = expr;
        while (true) {
            switch (cur.kind) {
                .field_access => |fa| cur = fa.object,
                .index => |ix| cur = ix.object,
                .path => {
                    if (self.typed.ident_refs.get(cur)) |vinfo| {
                        if (!vinfo.is_mut) {
                            self.diags.reportError(expr.span, "{s} ('{s}')", .{ err_msg, vinfo.name });
                        }
                    }
                    return;
                },
                else => {
                    self.diags.reportError(expr.span, "expression is not a mutable place", .{});
                    return;
                },
            }
        }
    }
};
