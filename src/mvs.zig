const std = @import("std");
const span_mod = @import("span.zig");
const Span = span_mod.Span;
const Diagnostics = span_mod.Diagnostics;
const ast = @import("ast.zig");
const types_mod = @import("types.zig");
const VarId = types_mod.VarId;
const checker_mod = @import("checker.zig");
const TypedProgram = checker_mod.TypedProgram;

pub const VarState = enum {
    live,
    moved,
};

pub const PathSegment = union(enum) {
    field: []const u8,
    const_index: i64,
    dynamic_index,
};

pub const Access = struct {
    root_var: VarId,
    root_name: []const u8,
    segments: []const PathSegment,
    is_exclusive: bool,
    span: Span,
};

/// Result of MVS analysis consumed by Codegen to emit leak-free conditional deinit.
pub const MvsResult = struct {
    /// Expressions that transfer ownership out of a local variable (so codegen sets `<var>_moved = true`).
    moved_exprs: std.AutoHashMap(*const ast.Expr, VarId),
    /// Variables that are moved on at least one path (need a runtime `<var>_moved` flag).
    ever_moved_vars: std.AutoHashMap(VarId, void),

    pub fn init(arena: std.mem.Allocator) MvsResult {
        return .{
            .moved_exprs = std.AutoHashMap(*const ast.Expr, VarId).init(arena),
            .ever_moved_vars = std.AutoHashMap(VarId, void).init(arena),
        };
    }
};

pub const MvsChecker = struct {
    arena: std.mem.Allocator,
    diags: *Diagnostics,
    typed: *const TypedProgram,
    result: MvsResult,
    states: std.AutoHashMap(VarId, VarState),

    pub fn init(arena: std.mem.Allocator, diags: *Diagnostics, typed: *const TypedProgram) MvsChecker {
        return .{
            .arena = arena,
            .diags = diags,
            .typed = typed,
            .result = MvsResult.init(arena),
            .states = std.AutoHashMap(VarId, VarState).init(arena),
        };
    }

    pub fn check(self: *MvsChecker, program: *const ast.Program) !MvsResult {
        for (program.decls) |*decl| {
            if (decl.kind == .fn_decl) {
                try self.checkFn(&decl.kind.fn_decl);
            }
        }
        return self.result;
    }

    fn checkFn(self: *MvsChecker, f: *const ast.FnDecl) !void {
        self.states.clearRetainingCapacity();

        for (f.params) |*p| {
            if (self.typed.param_vars.get(p)) |vinfo| {
                try self.states.put(vinfo.id, .live);
            }
        }

        try self.checkBlock(&f.body);
    }

    fn checkBlock(self: *MvsChecker, block: *const ast.Block) anyerror!void {
        for (block.stmts) |stmt| {
            try self.checkStmt(stmt);
        }
    }

    fn checkStmt(self: *MvsChecker, stmt: *const ast.Stmt) anyerror!void {
        switch (stmt.kind) {
            .var_decl => |vd| {
                try self.checkExpr(vd.init, true);
                if (self.typed.var_decls.get(stmt)) |vinfo| {
                    try self.states.put(vinfo.id, .live);
                }
            },
            .return_stmt => |rs| {
                if (rs.value) |val| {
                    try self.checkExpr(val, true);
                }
            },
            .if_stmt => |ifs| {
                try self.checkExpr(ifs.cond, false);

                var then_states = try self.cloneStates();
                var else_states = try self.cloneStates();

                const saved = self.states;
                self.states = then_states;
                try self.checkBlock(&ifs.then_block);
                then_states = self.states;

                if (ifs.else_branch) |eb| {
                    self.states = else_states;
                    switch (eb) {
                        .block => |*b| try self.checkBlock(b),
                        .else_if => |elif| try self.checkStmt(elif),
                    }
                    else_states = self.states;
                }

                // Merge: if moved in EITHER branch, mark moved.
                self.states = saved;
                var it = self.states.iterator();
                while (it.next()) |entry| {
                    const vid = entry.key_ptr.*;
                    const t_state = then_states.get(vid) orelse .live;
                    const e_state = else_states.get(vid) orelse .live;
                    if (t_state == .moved or e_state == .moved) {
                        entry.value_ptr.* = .moved;
                    }
                }
            },
            .while_stmt => |ws| {
                const pre_loop = try self.cloneStates();
                try self.checkExpr(ws.cond, false);
                try self.checkBlock(&ws.body);
                self.checkLoopMoves(&pre_loop, ws.body.span);
            },
            .for_stmt => |fs| {
                try self.checkExpr(fs.iterable, false);
                if (self.typed.var_decls.get(stmt)) |vinfo| {
                    try self.states.put(vinfo.id, .live);
                }
                const pre_loop = try self.cloneStates();
                try self.checkBlock(&fs.body);
                self.checkLoopMoves(&pre_loop, fs.body.span);
            },
            .match_stmt => |ms| {
                try self.checkExpr(ms.scrutinee, false);
                var merged = try self.cloneStates();
                const base = try self.cloneStates();

                for (ms.arms) |*arm| {
                    self.states = try cloneMap(self.arena, &base);
                    if (self.typed.match_arm_bindings.get(arm)) |bindings| {
                        for (bindings) |b| {
                            try self.states.put(b.id, .live);
                        }
                    }
                    switch (arm.body) {
                        .expr => |e| try self.checkExpr(e, false),
                        .block => |*b| try self.checkBlock(b),
                    }
                    var it = merged.iterator();
                    while (it.next()) |entry| {
                        const arm_state = self.states.get(entry.key_ptr.*) orelse .live;
                        if (arm_state == .moved) {
                            entry.value_ptr.* = .moved;
                        }
                    }
                }
                self.states = merged;
            },
            .assign_stmt => |as| {
                try self.checkExpr(as.value, as.op == .assign);
                if (as.op == .assign and as.target.kind == .path) {
                    // Whole-variable reassignment restores Live!
                    if (self.typed.ident_refs.get(as.target)) |vinfo| {
                        try self.states.put(vinfo.id, .live);
                        return;
                    }
                }
                // Field/index assignment or compound assignment requires target to be Live.
                try self.checkExpr(as.target, false);
            },
            .expr_stmt => |e| {
                try self.checkExpr(e, false);
            },
        }
    }

    fn checkLoopMoves(self: *MvsChecker, pre_loop: *const std.AutoHashMap(VarId, VarState), span: Span) void {
        var it = pre_loop.iterator();
        while (it.next()) |entry| {
            const vid = entry.key_ptr.*;
            if (entry.value_ptr.* == .live) {
                if (self.states.get(vid)) |after| {
                    if (after == .moved) {
                        const name = if (self.typed.all_vars.get(vid)) |vi| vi.name else "<var>";
                        self.diags.reportError(span, "value '{s}' moved inside loop body (would be moved on next iteration); use '.clone()' or move after the loop", .{name});
                    }
                }
            }
        }
    }

    /// Checks an expression for use-after-move and call-site exclusivity.
    /// If `consume` is true and `expr` is a local variable of heap-backed type,
    /// ownership is transferred (variable is marked Moved).
    fn checkExpr(self: *MvsChecker, expr: *const ast.Expr, consume: bool) anyerror!void {
        switch (expr.kind) {
            .int_lit, .float_lit, .string_lit, .char_lit, .bool_lit => {},
            .path => {
                if (self.typed.ident_refs.get(expr)) |vinfo| {
                    const st = self.states.get(vinfo.id) orelse .live;
                    if (st == .moved) {
                        self.diags.reportError(expr.span, "use of moved value '{s}'", .{vinfo.name});
                        return;
                    }
                    if (consume and self.typed.registry.isHeapBacked(vinfo.ty)) {
                        try self.moveVar(expr, vinfo);
                    }
                }
            },
            .struct_init => |si| {
                for (si.fields) |f| {
                    try self.checkExpr(f.value, true);
                }
            },
            .list_lit => |elems| {
                for (elems) |e| {
                    try self.checkExpr(e, true);
                }
            },
            .field_access => |fa| {
                try self.checkExpr(fa.object, false);
            },
            .index => |ix| {
                try self.checkExpr(ix.object, false);
                try self.checkExpr(ix.index, false);
            },
            .try_expr => |inner| {
                try self.checkExpr(inner, false);
            },
            .unary => |u| {
                try self.checkExpr(u.operand, false);
            },
            .binary => |b| {
                try self.checkExpr(b.left, false);
                try self.checkExpr(b.right, false);
            },
            .call => |c| {
                try self.checkCall(expr, c.callee, c.args);
            },
        }
    }

    fn checkCall(self: *MvsChecker, call_expr: *const ast.Expr, callee: *const ast.Expr, args: []const ast.CallArg) !void {
        const target = self.typed.call_targets.get(call_expr) orelse {
            for (args) |arg| try self.checkExpr(arg.expr, false);
            return;
        };

        // Step 1: Collect call-site accesses for Law of Exclusivity check.
        var accesses: std.ArrayList(Access) = .empty;

        switch (target) {
            .user_fn => |fname| {
                const fn_def = self.typed.registry.fns.get(fname);
                for (args, 0..) |arg, idx| {
                    const pmode: ast.ParamMode = if (fn_def != null and idx < fn_def.?.params.len)
                        fn_def.?.params[idx].mode
                    else
                        arg.mode;
                    const is_excl = (pmode == .inout or pmode == .move);
                    if (try self.extractAccess(arg.expr, is_excl, arg.span)) |acc| {
                        try accesses.append(self.arena, acc);
                    }
                }
            },
            .method => |mk| {
                if (callee.kind == .field_access) {
                    const recv = callee.kind.field_access.object;
                    const recv_excl = switch (mk) {
                        .list_push, .list_resize, .cmd_pipe, .cmd_output => true,
                        else => false,
                    };
                    if (try self.extractAccess(recv, recv_excl, recv.span)) |acc| {
                        try accesses.append(self.arena, acc);
                    }
                }
                for (args) |arg| {
                    const is_excl = (mk == .list_push or mk == .cmd_pipe or arg.mode != .let);
                    if (try self.extractAccess(arg.expr, is_excl, arg.span)) |acc| {
                        try accesses.append(self.arena, acc);
                    }
                }
            },
            else => {
                for (args) |arg| {
                    if (try self.extractAccess(arg.expr, arg.mode != .let, arg.span)) |acc| {
                        try accesses.append(self.arena, acc);
                    }
                }
            },
        }

        // Check all pairs of accesses for exclusivity violations!
        for (accesses.items, 0..) |a, i| {
            for (accesses.items[i + 1 ..]) |b| {
                if (a.root_var == b.root_var and (a.is_exclusive or b.is_exclusive)) {
                    if (pathsOverlap(a.segments, b.segments)) {
                        if (a.is_exclusive and b.is_exclusive) {
                            self.diags.reportError(b.span, "exclusivity violation: cannot pass '{s}' mutably ('inout'/'move') more than once in the same call", .{a.root_name});
                        } else {
                            self.diags.reportError(b.span, "exclusivity violation: cannot borrow '{s}' as both 'let' and 'inout'/'move' in the same call", .{a.root_name});
                        }
                    }
                }
            }
        }

        // Step 2: Check sub-expressions and apply moves.
        switch (target) {
            .user_fn => |fname| {
                const fn_def = self.typed.registry.fns.get(fname);
                for (args, 0..) |arg, idx| {
                    const is_move = if (fn_def != null and idx < fn_def.?.params.len)
                        fn_def.?.params[idx].mode == .move
                    else
                        arg.mode == .move;
                    try self.checkExpr(arg.expr, is_move);
                }
            },
            .method => |mk| {
                if (callee.kind == .field_access) {
                    const recv = callee.kind.field_access.object;
                    const recv_move = (mk == .cmd_pipe or mk == .cmd_output);
                    try self.checkExpr(recv, recv_move);
                }
                for (args) |arg| {
                    const arg_move = (mk == .list_push or mk == .cmd_pipe);
                    try self.checkExpr(arg.expr, arg_move);
                }
            },
            .option_some, .result_ok, .result_err, .enum_variant => {
                for (args) |arg| {
                    try self.checkExpr(arg.expr, true);
                }
            },
            .builtin_cmd => {
                for (args) |arg| {
                    try self.checkExpr(arg.expr, false);
                }
            },
            else => {
                for (args) |arg| {
                    try self.checkExpr(arg.expr, false);
                }
            },
        }
    }

    fn moveVar(self: *MvsChecker, expr: *const ast.Expr, vinfo: types_mod.VarInfo) !void {
        if (vinfo.param_mode) |pm| {
            if (pm == .let or pm == .inout) {
                self.diags.reportError(expr.span, "cannot move out of borrowed parameter '{s}'; use '.clone()' instead", .{vinfo.name});
                return;
            }
        }
        if (vinfo.is_loop_inout) {
            self.diags.reportError(expr.span, "cannot move out of 'for inout' loop element '{s}'", .{vinfo.name});
            return;
        }
        try self.states.put(vinfo.id, .moved);
        try self.result.moved_exprs.put(expr, vinfo.id);
        try self.result.ever_moved_vars.put(vinfo.id, {});
    }

    fn extractAccess(self: *MvsChecker, expr: *const ast.Expr, is_exclusive: bool, span: Span) !?Access {
        var rev_segs: std.ArrayList(PathSegment) = .empty;
        var cur = expr;
        while (true) {
            switch (cur.kind) {
                .field_access => |fa| {
                    try rev_segs.append(self.arena, .{ .field = fa.field });
                    cur = fa.object;
                },
                .index => |ix| {
                    if (ix.index.kind == .int_lit) {
                        try rev_segs.append(self.arena, .{ .const_index = ix.index.kind.int_lit });
                    } else {
                        try rev_segs.append(self.arena, .dynamic_index);
                    }
                    cur = ix.object;
                },
                .path => {
                    if (self.typed.ident_refs.get(cur)) |vinfo| {
                        // Reverse segments so they go from root -> leaf.
                        std.mem.reverse(PathSegment, rev_segs.items);
                        return .{
                            .root_var = vinfo.id,
                            .root_name = vinfo.name,
                            .segments = try rev_segs.toOwnedSlice(self.arena),
                            .is_exclusive = is_exclusive,
                            .span = span,
                        };
                    }
                    return null;
                },
                else => return null,
            }
        }
    }

    fn cloneStates(self: *MvsChecker) !std.AutoHashMap(VarId, VarState) {
        return cloneMap(self.arena, &self.states);
    }
};

fn cloneMap(arena: std.mem.Allocator, src: *const std.AutoHashMap(VarId, VarState)) !std.AutoHashMap(VarId, VarState) {
    var dst = std.AutoHashMap(VarId, VarState).init(arena);
    var it = src.iterator();
    while (it.next()) |entry| {
        try dst.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    return dst;
}

/// Returns true if two access paths on the same root variable may overlap.
/// Disjoint struct fields (`a.x`, `a.y`) and distinct constant indices (`a[0]`, `a[1]`)
/// return false; prefixes (`a`, `a.x`) and dynamic indices (`a[i]`, `a[j]`) return true.
pub fn pathsOverlap(a: []const PathSegment, b: []const PathSegment) bool {
    const min_len = @min(a.len, b.len);
    var i: usize = 0;
    while (i < min_len) : (i += 1) {
        switch (a[i]) {
            .field => |fa| {
                if (b[i] == .field and !std.mem.eql(u8, fa, b[i].field)) {
                    return false;
                }
            },
            .const_index => |ia| {
                if (b[i] == .const_index and ia != b[i].const_index) {
                    return false;
                }
            },
            .dynamic_index => {},
        }
    }
    return true;
}

test "pathsOverlap disjoint fields and indices" {
    const a_x = [_]PathSegment{.{ .field = "x" }};
    const a_y = [_]PathSegment{.{ .field = "y" }};
    try std.testing.expect(!pathsOverlap(&a_x, &a_y));
    try std.testing.expect(pathsOverlap(&a_x, &a_x));
    try std.testing.expect(pathsOverlap(&.{}, &a_x));

    const idx0 = [_]PathSegment{.{ .const_index = 0 }};
    const idx1 = [_]PathSegment{.{ .const_index = 1 }};
    const idxd = [_]PathSegment{.dynamic_index};
    try std.testing.expect(!pathsOverlap(&idx0, &idx1));
    try std.testing.expect(pathsOverlap(&idx0, &idx0));
    try std.testing.expect(pathsOverlap(&idxd, &idxd));
    try std.testing.expect(pathsOverlap(&idx0, &idxd));
}
