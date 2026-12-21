const std = @import("std");
const span_mod = @import("span.zig");
const Span = span_mod.Span;
const Diagnostics = span_mod.Diagnostics;
const ast = @import("ast.zig");
const modules_mod = @import("modules.zig");
const LoadedProgram = modules_mod.LoadedProgram;
const types_mod = @import("types.zig");
const VarId = types_mod.VarId;
const checker_mod = @import("checker.zig");
const TypedProgram = checker_mod.TypedProgram;

pub const LockKind = enum {
    none,
    atomic,
    rwlock,
    mutex,
};

pub const AutoLockInfo = struct {
    var_id: VarId,
    lock_id: u32, // Deterministic global lock ID for deadlock-free ascending acquisition
    kind: LockKind,
};

pub const ParallelRegionInfo = struct {
    /// Outer variables captured by this parallel region.
    captured_vars: []const VarId,
    /// Auto-locked variables used in this region, sorted in ascending `lock_id` order.
    ordered_locks: []const VarId,
};

pub const ConcurrencyResult = struct {
    /// Maps each auto-locked VarId to its inferred lock kind and global lock_id.
    var_locks: std.AutoHashMap(VarId, AutoLockInfo),
    /// Maps each `parallel` / `parallel for` statement to its captured vars and lock order.
    regions: std.AutoHashMap(*const ast.Stmt, ParallelRegionInfo),

    pub fn init(arena: std.mem.Allocator) ConcurrencyResult {
        return .{
            .var_locks = std.AutoHashMap(VarId, AutoLockInfo).init(arena),
            .regions = std.AutoHashMap(*const ast.Stmt, ParallelRegionInfo).init(arena),
        };
    }

    pub fn getLock(self: *const ConcurrencyResult, vid: VarId) ?AutoLockInfo {
        return self.var_locks.get(vid);
    }
};

pub const ConcurrencyOptions = struct {
    warn_auto_lock: bool = false,
};

const AccessCounts = struct {
    reads: usize = 0,
    writes: usize = 0,
    first_span: Span,
};

pub const ConcurrencyAnalyzer = struct {
    arena: std.mem.Allocator,
    diags: *Diagnostics,
    typed: *const TypedProgram,
    options: ConcurrencyOptions,
    result: ConcurrencyResult,
    next_lock_id: u32 = 1,

    pub fn init(
        arena: std.mem.Allocator,
        diags: *Diagnostics,
        typed: *const TypedProgram,
        options: ConcurrencyOptions,
    ) ConcurrencyAnalyzer {
        return .{
            .arena = arena,
            .diags = diags,
            .typed = typed,
            .options = options,
            .result = ConcurrencyResult.init(arena),
        };
    }

    pub fn analyzeLoaded(self: *ConcurrencyAnalyzer, loaded: *const LoadedProgram) !ConcurrencyResult {
        for (loaded.modules) |*mod| {
            for (mod.program.decls) |*decl| {
                if (decl.kind == .fn_decl) {
                    const fn_warn = (decl.attr != null and std.mem.eql(u8, decl.attr.?, "warn_lock"));
                    try self.walkBlock(&decl.kind.fn_decl.body, fn_warn);
                }
            }
        }
        return self.result;
    }

    fn walkBlock(self: *ConcurrencyAnalyzer, block: *const ast.Block, warn_lock: bool) anyerror!void {
        for (block.stmts) |stmt| {
            try self.walkStmt(stmt, warn_lock);
        }
    }

    fn walkStmt(self: *ConcurrencyAnalyzer, stmt: *const ast.Stmt, parent_warn: bool) anyerror!void {
        const warn_here = parent_warn or (stmt.attr != null and std.mem.eql(u8, stmt.attr.?, "warn_lock"));
        switch (stmt.kind) {
            .parallel_block => |*blk| {
                try self.analyzeParallelRegion(stmt, blk, null, null, warn_here);
            },
            .parallel_for => |*fs| {
                const loop_var_id: ?VarId = if (self.typed.var_decls.get(stmt)) |vi| vi.id else null;
                const iter_var_id: ?VarId = if (fs.iterable.kind == .path)
                    if (self.typed.ident_refs.get(fs.iterable)) |vi| vi.id else null
                else
                    null;
                try self.analyzeParallelRegion(stmt, &fs.body, loop_var_id, iter_var_id, warn_here);
            },
            .if_stmt => |ifs| {
                try self.walkBlock(&ifs.then_block, warn_here);
                if (ifs.else_branch) |eb| {
                    switch (eb) {
                        .block => |*b| try self.walkBlock(b, warn_here),
                        .else_if => |elif| try self.walkStmt(elif, warn_here),
                    }
                }
            },
            .while_stmt => |ws| try self.walkBlock(&ws.body, warn_here),
            .for_stmt => |fs| try self.walkBlock(&fs.body, warn_here),
            .react_block => |*blk| try self.walkBlock(blk, warn_here),
            .match_stmt => |ms| {
                for (ms.arms) |*arm| {
                    if (arm.body == .block) try self.walkBlock(&arm.body.block, warn_here);
                }
            },
            else => {},
        }
    }

    fn analyzeParallelRegion(
        self: *ConcurrencyAnalyzer,
        stmt: *const ast.Stmt,
        body: *const ast.Block,
        disjoint_loop_var: ?VarId,
        iterable_var: ?VarId,
        warn_lock_attr: bool,
    ) !void {
        var locals = std.AutoHashMap(VarId, void).init(self.arena);
        if (disjoint_loop_var) |lv| try locals.put(lv, {});

        var accesses = std.AutoHashMap(VarId, AccessCounts).init(self.arena);
        try self.collectBlockAccesses(body, &locals, &accesses);

        var captured: std.ArrayList(VarId) = .empty;
        var locked: std.ArrayList(VarId) = .empty;

        var it = accesses.iterator();
        while (it.next()) |entry| {
            const vid = entry.key_ptr.*;
            if (iterable_var != null and vid == iterable_var.?) continue;
            const counts = entry.value_ptr.*;
            try captured.append(self.arena, vid);

            if (counts.writes == 0) {
                // Read-only across threads -> no lock needed!
                continue;
            }

            const vinfo = self.typed.all_vars.get(vid) orelse continue;
            // Explicit Atomic<T>, RingBuffer, Channel are already thread-safe.
            if (vinfo.ty.* == .atomic_t or vinfo.ty.* == .ring_buffer_t or vinfo.ty.* == .channel_t) {
                continue;
            }

            const inferred_kind: LockKind = if (vinfo.ty.isInt() or vinfo.ty.* == .bool_t)
                .atomic
            else if (counts.reads > counts.writes)
                .rwlock
            else
                .mutex;

            if (!self.result.var_locks.contains(vid)) {
                const lid = self.next_lock_id;
                self.next_lock_id += 1;
                try self.result.var_locks.put(vid, .{
                    .var_id = vid,
                    .lock_id = lid,
                    .kind = inferred_kind,
                });

                if ((inferred_kind == .mutex or inferred_kind == .rwlock) and
                    (self.options.warn_auto_lock or warn_lock_attr))
                {
                    const lock_name = if (inferred_kind == .rwlock) "RwLock" else "Mutex";
                    self.diags.reportWarning(counts.first_span, "auto-lock inserted: shared mutated variable '{s}' wrapped in {s} (lock_id={d})", .{ vinfo.name, lock_name, lid });
                }
            }

            if (inferred_kind == .mutex or inferred_kind == .rwlock) {
                try locked.append(self.arena, vid);
            }
        }

        // Sort captured vars and locked vars in deterministic ascending lock_id / VarId order
        // to guarantee deadlock-free global lock acquisition order!
        std.mem.sort(VarId, captured.items, {}, struct {
            fn lessThan(_: void, a: VarId, b: VarId) bool {
                return a < b;
            }
        }.lessThan);

        const locks_map = &self.result.var_locks;
        std.mem.sort(VarId, locked.items, locks_map, struct {
            fn lessThan(ctx: *const std.AutoHashMap(VarId, AutoLockInfo), a: VarId, b: VarId) bool {
                const la = if (ctx.get(a)) |info| info.lock_id else a;
                const lb = if (ctx.get(b)) |info| info.lock_id else b;
                return la < lb;
            }
        }.lessThan);

        try self.result.regions.put(stmt, .{
            .captured_vars = try captured.toOwnedSlice(self.arena),
            .ordered_locks = try locked.toOwnedSlice(self.arena),
        });
    }

    fn collectBlockAccesses(
        self: *ConcurrencyAnalyzer,
        block: *const ast.Block,
        locals: *std.AutoHashMap(VarId, void),
        accesses: *std.AutoHashMap(VarId, AccessCounts),
    ) anyerror!void {
        for (block.stmts) |stmt| {
            try self.collectStmtAccesses(stmt, locals, accesses);
        }
    }

    fn collectStmtAccesses(
        self: *ConcurrencyAnalyzer,
        stmt: *const ast.Stmt,
        locals: *std.AutoHashMap(VarId, void),
        accesses: *std.AutoHashMap(VarId, AccessCounts),
    ) anyerror!void {
        switch (stmt.kind) {
            .var_decl => |vd| {
                try self.collectExprAccesses(vd.init, false, locals, accesses);
                if (self.typed.var_decls.get(stmt)) |vi| {
                    try locals.put(vi.id, {});
                }
            },
            .return_stmt => |rs| {
                if (rs.value) |v| try self.collectExprAccesses(v, false, locals, accesses);
            },
            .if_stmt => |ifs| {
                try self.collectExprAccesses(ifs.cond, false, locals, accesses);
                try self.collectBlockAccesses(&ifs.then_block, locals, accesses);
                if (ifs.else_branch) |eb| {
                    switch (eb) {
                        .block => |*b| try self.collectBlockAccesses(b, locals, accesses),
                        .else_if => |elif| try self.collectStmtAccesses(elif, locals, accesses),
                    }
                }
            },
            .while_stmt => |ws| {
                try self.collectExprAccesses(ws.cond, false, locals, accesses);
                try self.collectBlockAccesses(&ws.body, locals, accesses);
            },
            .for_stmt => |fs| {
                try self.collectExprAccesses(fs.iterable, fs.is_inout, locals, accesses);
                if (self.typed.var_decls.get(stmt)) |vi| try locals.put(vi.id, {});
                try self.collectBlockAccesses(&fs.body, locals, accesses);
            },
            .match_stmt => |ms| {
                try self.collectExprAccesses(ms.scrutinee, false, locals, accesses);
                for (ms.arms) |*arm| {
                    if (self.typed.match_arm_bindings.get(arm)) |bs| {
                        for (bs) |b| try locals.put(b.id, {});
                    }
                    switch (arm.body) {
                        .expr => |e| try self.collectExprAccesses(e, false, locals, accesses),
                        .block => |*b| try self.collectBlockAccesses(b, locals, accesses),
                    }
                }
            },
            .assign_stmt => |as| {
                try self.collectExprAccesses(as.value, false, locals, accesses);
                try self.collectExprAccesses(as.target, true, locals, accesses);
            },
            .expr_stmt => |e| {
                try self.collectExprAccesses(e, false, locals, accesses);
            },
            else => {},
        }
    }

    fn collectExprAccesses(
        self: *ConcurrencyAnalyzer,
        expr: *const ast.Expr,
        is_write: bool,
        locals: *const std.AutoHashMap(VarId, void),
        accesses: *std.AutoHashMap(VarId, AccessCounts),
    ) anyerror!void {
        switch (expr.kind) {
            .path => {
                if (self.typed.ident_refs.get(expr)) |vi| {
                    if (locals.contains(vi.id)) return;
                    const gop = try accesses.getOrPut(vi.id);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = .{ .first_span = expr.span };
                    }
                    if (is_write) gop.value_ptr.writes += 1 else gop.value_ptr.reads += 1;
                }
            },
            .field_access => |fa| try self.collectExprAccesses(fa.object, is_write, locals, accesses),
            .index => |ix| {
                try self.collectExprAccesses(ix.object, is_write, locals, accesses);
                try self.collectExprAccesses(ix.index, false, locals, accesses);
            },
            .unary => |u| try self.collectExprAccesses(u.operand, false, locals, accesses),
            .binary => |b| {
                try self.collectExprAccesses(b.left, false, locals, accesses);
                try self.collectExprAccesses(b.right, false, locals, accesses);
            },
            .try_expr => |inner| try self.collectExprAccesses(inner, false, locals, accesses),
            .bg_expr => |inner| try self.collectExprAccesses(inner, false, locals, accesses),
            .list_lit => |elems| {
                for (elems) |e| try self.collectExprAccesses(e, false, locals, accesses);
            },
            .struct_init => |si| {
                for (si.fields) |f| try self.collectExprAccesses(f.value, false, locals, accesses);
            },
            .call => |c| {
                if (c.callee.kind == .field_access) {
                    const mut_recv = if (self.typed.call_targets.get(expr)) |ct|
                        ct == .method and switch (ct.method) {
                            .list_push, .list_resize, .map_insert, .map_remove, .set_insert, .set_remove => true,
                            else => false,
                        }
                    else
                        false;
                    try self.collectExprAccesses(c.callee.kind.field_access.object, mut_recv, locals, accesses);
                }
                for (c.args) |arg| {
                    try self.collectExprAccesses(arg.expr, arg.mode != .let, locals, accesses);
                }
            },
            else => {},
        }
    }
};
