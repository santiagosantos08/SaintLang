const std = @import("std");
const ast = @import("ast.zig");
const modules_mod = @import("modules.zig");
const LoadedProgram = modules_mod.LoadedProgram;
const types_mod = @import("types.zig");
const VarId = types_mod.VarId;
const checker_mod = @import("checker.zig");
const TypedProgram = checker_mod.TypedProgram;

/// A single reactive statement or sub-block inside a `react { ... }` (or future M3 `view { ... }`) block.
/// Decoupled from any UI backend so Milestone 3 can plug SDL3/GPU nodes directly onto this graph.
pub const ReactiveUnit = struct {
    unit_id: u32,
    stmt: *const ast.Stmt,
    /// Outer state / `bg`-bound variables read by this reactive unit.
    deps: []const VarId,
};

pub const ReactBlockInfo = struct {
    block_id: u32,
    units: []const ReactiveUnit,
};

pub const ReactivityGraph = struct {
    /// Maps each `react { ... }` statement to its analyzed reactive units and dependencies.
    blocks: std.AutoHashMap(*const ast.Stmt, ReactBlockInfo),
    /// Maps each variable ID to all reactive unit IDs that depend on it.
    var_dependents: std.AutoHashMap(VarId, []const u32),
    /// All variables that are read by at least one reactive unit (need dirty-bit tracking).
    tracked_vars: std.AutoHashMap(VarId, void),
    has_react: bool = false,
    has_bg: bool = false,

    pub fn init(arena: std.mem.Allocator) ReactivityGraph {
        return .{
            .blocks = std.AutoHashMap(*const ast.Stmt, ReactBlockInfo).init(arena),
            .var_dependents = std.AutoHashMap(VarId, []const u32).init(arena),
            .tracked_vars = std.AutoHashMap(VarId, void).init(arena),
        };
    }
};

pub const ReactivityAnalyzer = struct {
    arena: std.mem.Allocator,
    typed: *const TypedProgram,
    graph: ReactivityGraph,
    next_block_id: u32 = 1,
    next_unit_id: u32 = 1,

    pub fn init(arena: std.mem.Allocator, typed: *const TypedProgram) ReactivityAnalyzer {
        return .{
            .arena = arena,
            .typed = typed,
            .graph = ReactivityGraph.init(arena),
        };
    }

    pub fn analyzeLoaded(self: *ReactivityAnalyzer, loaded: *const LoadedProgram) !ReactivityGraph {
        if (self.typed.bg_bound_vars.count() > 0) {
            self.graph.has_bg = true;
        }

        var dep_lists = std.AutoHashMap(VarId, std.ArrayList(u32)).init(self.arena);

        for (loaded.modules) |*mod| {
            for (mod.program.decls) |*decl| {
                if (decl.kind == .fn_decl) {
                    try self.walkBlock(&decl.kind.fn_decl.body, &dep_lists);
                }
            }
        }

        var it = dep_lists.iterator();
        while (it.next()) |entry| {
            try self.graph.var_dependents.put(entry.key_ptr.*, try entry.value_ptr.toOwnedSlice(self.arena));
        }

        return self.graph;
    }

    fn walkBlock(self: *ReactivityAnalyzer, block: *const ast.Block, dep_lists: *std.AutoHashMap(VarId, std.ArrayList(u32))) anyerror!void {
        for (block.stmts) |stmt| {
            switch (stmt.kind) {
                .react_block => |*blk| {
                    self.graph.has_react = true;
                    try self.analyzeReactBlock(stmt, blk, dep_lists);
                },
                .view_block => |*blk| {
                    self.graph.has_react = true;
                    try self.analyzeReactBlock(stmt, blk, dep_lists);
                },
                .window_block => |*wb| try self.walkBlock(&wb.body, dep_lists),
                .unsafe_block => |*blk| try self.walkBlock(blk, dep_lists),
                .a11y_block => |*ab| try self.walkBlock(&ab.body, dep_lists),
                .if_stmt => |ifs| {
                    try self.walkBlock(&ifs.then_block, dep_lists);
                    if (ifs.else_branch) |eb| {
                        switch (eb) {
                            .block => |*b| try self.walkBlock(b, dep_lists),
                            .else_if => |elif| {
                                const arr = [_]*ast.Stmt{elif};
                                const fake = ast.Block{ .stmts = &arr, .span = elif.span };
                                try self.walkBlock(&fake, dep_lists);
                            },
                        }
                    }
                },
                .while_stmt => |ws| try self.walkBlock(&ws.body, dep_lists),
                .for_stmt => |fs| try self.walkBlock(&fs.body, dep_lists),
                .parallel_block => |*blk| try self.walkBlock(blk, dep_lists),
                .parallel_for => |fs| try self.walkBlock(&fs.body, dep_lists),
                .match_stmt => |ms| {
                    for (ms.arms) |*arm| {
                        if (arm.body == .block) try self.walkBlock(&arm.body.block, dep_lists);
                    }
                },
                else => {},
            }
        }
    }

    fn analyzeReactBlock(
        self: *ReactivityAnalyzer,
        react_stmt: *const ast.Stmt,
        blk: *const ast.Block,
        dep_lists: *std.AutoHashMap(VarId, std.ArrayList(u32)),
    ) !void {
        const block_id = self.next_block_id;
        self.next_block_id += 1;

        var units: std.ArrayList(ReactiveUnit) = .empty;
        for (blk.stmts) |stmt| {
            const uid = self.next_unit_id;
            self.next_unit_id += 1;

            var locals = std.AutoHashMap(VarId, void).init(self.arena);
            var deps_set = std.AutoHashMap(VarId, void).init(self.arena);
            try self.collectStmtReads(stmt, &locals, &deps_set);

            var deps: std.ArrayList(VarId) = .empty;
            var dit = deps_set.keyIterator();
            while (dit.next()) |vid_ptr| {
                const vid = vid_ptr.*;
                try deps.append(self.arena, vid);
                try self.graph.tracked_vars.put(vid, {});
                const gop = try dep_lists.getOrPut(vid);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(self.arena, uid);
            }

            try units.append(self.arena, .{
                .unit_id = uid,
                .stmt = stmt,
                .deps = try deps.toOwnedSlice(self.arena),
            });
        }

        try self.graph.blocks.put(react_stmt, .{
            .block_id = block_id,
            .units = try units.toOwnedSlice(self.arena),
        });
    }

    fn collectStmtReads(
        self: *ReactivityAnalyzer,
        stmt: *const ast.Stmt,
        locals: *std.AutoHashMap(VarId, void),
        deps: *std.AutoHashMap(VarId, void),
    ) anyerror!void {
        switch (stmt.kind) {
            .var_decl => |vd| {
                try self.collectExprReads(vd.init, locals, deps);
                if (self.typed.var_decls.get(stmt)) |vi| try locals.put(vi.id, {});
            },
            .return_stmt => |rs| {
                if (rs.value) |v| try self.collectExprReads(v, locals, deps);
            },
            .if_stmt => |ifs| {
                try self.collectExprReads(ifs.cond, locals, deps);
                for (ifs.then_block.stmts) |s| try self.collectStmtReads(s, locals, deps);
                if (ifs.else_branch) |eb| {
                    switch (eb) {
                        .block => |*b| for (b.stmts) |s| try self.collectStmtReads(s, locals, deps),
                        .else_if => |elif| try self.collectStmtReads(elif, locals, deps),
                    }
                }
            },
            .while_stmt => |ws| {
                try self.collectExprReads(ws.cond, locals, deps);
                for (ws.body.stmts) |s| try self.collectStmtReads(s, locals, deps);
            },
            .for_stmt => |fs| {
                try self.collectExprReads(fs.iterable, locals, deps);
                if (self.typed.var_decls.get(stmt)) |vi| try locals.put(vi.id, {});
                for (fs.body.stmts) |s| try self.collectStmtReads(s, locals, deps);
            },
            .match_stmt => |ms| {
                try self.collectExprReads(ms.scrutinee, locals, deps);
                for (ms.arms) |*arm| {
                    if (self.typed.match_arm_bindings.get(arm)) |bs| {
                        for (bs) |b| try locals.put(b.id, {});
                    }
                    switch (arm.body) {
                        .expr => |e| try self.collectExprReads(e, locals, deps),
                        .block => |*b| for (b.stmts) |s| try self.collectStmtReads(s, locals, deps),
                    }
                }
            },
            .assign_stmt => |as| {
                try self.collectExprReads(as.value, locals, deps);
                if (as.op != .assign) {
                    try self.collectExprReads(as.target, locals, deps);
                }
            },
            .a11y_block => |*ab| {
                for (ab.body.stmts) |s| try self.collectStmtReads(s, locals, deps);
            },
            .unsafe_block => |*blk| {
                for (blk.stmts) |s| try self.collectStmtReads(s, locals, deps);
            },
            .expr_stmt => |e| try self.collectExprReads(e, locals, deps),
            else => {},
        }
    }

    fn collectExprReads(
        self: *ReactivityAnalyzer,
        expr: *const ast.Expr,
        locals: *const std.AutoHashMap(VarId, void),
        deps: *std.AutoHashMap(VarId, void),
    ) anyerror!void {
        switch (expr.kind) {
            .path => {
                if (self.typed.ident_refs.get(expr)) |vi| {
                    if (!locals.contains(vi.id)) {
                        try deps.put(vi.id, {});
                    }
                }
            },
            .field_access => |fa| try self.collectExprReads(fa.object, locals, deps),
            .index => |ix| {
                try self.collectExprReads(ix.object, locals, deps);
                try self.collectExprReads(ix.index, locals, deps);
            },
            .unary => |u| try self.collectExprReads(u.operand, locals, deps),
            .binary => |b| {
                try self.collectExprReads(b.left, locals, deps);
                try self.collectExprReads(b.right, locals, deps);
            },
            .try_expr => |inner| try self.collectExprReads(inner, locals, deps),
            .bg_expr => |inner| try self.collectExprReads(inner, locals, deps),
            .list_lit => |elems| {
                for (elems) |e| try self.collectExprReads(e, locals, deps);
            },
            .struct_init => |si| {
                for (si.fields) |f| try self.collectExprReads(f.value, locals, deps);
            },
            .call => |c| {
                if (c.callee.kind == .field_access) {
                    try self.collectExprReads(c.callee.kind.field_access.object, locals, deps);
                }
                for (c.args) |arg| try self.collectExprReads(arg.expr, locals, deps);
            },
            else => {},
        }
    }
};
