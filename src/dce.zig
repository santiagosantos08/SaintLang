const std = @import("std");
const ast = @import("ast.zig");
const modules_mod = @import("modules.zig");
const LoadedProgram = modules_mod.LoadedProgram;
const types_mod = @import("types.zig");
const Type = types_mod.Type;
const StructId = types_mod.StructId;
const EnumId = types_mod.EnumId;
const MachineId = types_mod.MachineId;
const checker_mod = @import("checker.zig");
const TypedProgram = checker_mod.TypedProgram;

/// Result of whole-program reachability DCE starting from `main()`.
/// Codegen uses this to omit unreachable functions, types, and unused runtime subsystems.
pub const Reachability = struct {
    fns: std.StringHashMap(void),
    extern_fns: std.StringHashMap(void),
    linked_c_libs: std.StringHashMap(void),
    structs: std.AutoHashMap(StructId, void),
    enums: std.AutoHashMap(EnumId, void),
    machines: std.AutoHashMap(MachineId, void),
    uses_scratch_arena: bool = false,
    uses_bg_runtime: bool = false,
    uses_parallel: bool = false,
    uses_net: bool = false,
    uses_audio: bool = false,
    uses_ui: bool = false,

    pub fn init(arena: std.mem.Allocator) Reachability {
        return .{
            .fns = std.StringHashMap(void).init(arena),
            .extern_fns = std.StringHashMap(void).init(arena),
            .linked_c_libs = std.StringHashMap(void).init(arena),
            .structs = std.AutoHashMap(StructId, void).init(arena),
            .enums = std.AutoHashMap(EnumId, void).init(arena),
            .machines = std.AutoHashMap(MachineId, void).init(arena),
        };
    }

    pub fn isFnReachable(self: *const Reachability, name: []const u8) bool {
        return self.fns.contains(name);
    }

    pub fn isExternReachable(self: *const Reachability, name: []const u8) bool {
        return self.extern_fns.contains(name);
    }

    pub fn isStructReachable(self: *const Reachability, id: StructId) bool {
        return self.structs.contains(id);
    }

    pub fn isEnumReachable(self: *const Reachability, id: EnumId) bool {
        return self.enums.contains(id);
    }

    pub fn isMachineReachable(self: *const Reachability, id: MachineId) bool {
        return self.machines.contains(id);
    }
};

pub const DcePass = struct {
    arena: std.mem.Allocator,
    typed: *const TypedProgram,
    reach: Reachability,
    worklist: std.ArrayList([]const u8) = .empty,

    pub fn init(arena: std.mem.Allocator, typed: *const TypedProgram) DcePass {
        return .{
            .arena = arena,
            .typed = typed,
            .reach = Reachability.init(arena),
        };
    }

    pub fn run(self: *DcePass, loaded: *const LoadedProgram) !Reachability {
        _ = loaded;
        if (self.typed.registry.fns.contains("main")) {
            try self.markFn("main");
        }
        // Keep @export_c functions as roots (C ABI callbacks / entry points).
        var fit = self.typed.registry.fns.iterator();
        while (fit.next()) |entry| {
            if (entry.value_ptr.is_export_c) {
                try self.markFn(entry.key_ptr.*);
            }
        }

        while (self.worklist.items.len > 0) {
            const fname = self.worklist.pop().?;
            const fn_def = self.typed.registry.fns.get(fname) orelse continue;

            for (fn_def.params) |p| try self.markType(p.ty);
            try self.markType(fn_def.return_type);
            for (fn_def.decl.requires_clauses) |req| try self.visitExpr(req);
            try self.visitBlock(&fn_def.decl.body);
        }

        return self.reach;
    }

    fn markFn(self: *DcePass, name: []const u8) !void {
        if (self.reach.fns.contains(name)) return;
        try self.reach.fns.put(name, {});
        try self.worklist.append(self.arena, name);
    }

    fn markType(self: *DcePass, ty: *const Type) anyerror!void {
        switch (ty.*) {
            .struct_t => |sid| {
                if (self.reach.structs.contains(sid)) return;
                try self.reach.structs.put(sid, {});
                for (self.typed.registry.structs.items[sid].fields) |f| {
                    try self.markType(f.ty);
                    if (f.default_expr) |de| try self.visitExpr(de);
                }
            },
            .enum_t => |eid| {
                if (self.reach.enums.contains(eid)) return;
                try self.reach.enums.put(eid, {});
                for (self.typed.registry.enums.items[eid].variants) |v| {
                    for (v.payload_types) |pt| try self.markType(pt);
                }
            },
            .machine_t => |mid| {
                if (self.reach.machines.contains(mid)) return;
                try self.reach.machines.put(mid, {});
                for (self.typed.registry.machines.items[mid].states) |st| {
                    for (st.payload_types) |pt| try self.markType(pt);
                }
            },
            .list_t => |inner| try self.markType(inner),
            .option_t => |inner| try self.markType(inner),
            .result_t => |r| {
                try self.markType(r.ok);
                try self.markType(r.err);
            },
            .map_t => |m| {
                try self.markType(m.key);
                try self.markType(m.val);
            },
            .set_t => |s| try self.markType(s),
            .slot_map_t => |s| try self.markType(s),
            .graph_t => |g| {
                try self.markType(g.node);
                try self.markType(g.edge);
            },
            .tree_t => |t| try self.markType(t),
            .linked_list_t => |l| try self.markType(l),
            .ring_buffer_t => |rb| try self.markType(rb.elem),
            .channel_t => |c| try self.markType(c),
            .atomic_t => |at| try self.markType(at),
            .tcp_listener_t, .udp_socket_t => {
                self.reach.uses_net = true;
            },
            .typestate_t => |ts| {
                if (ts.kind == .tcp_stream) self.reach.uses_net = true;
                if (ts.kind == .audio_stream) self.reach.uses_audio = true;
            },
            .raw_ptr_t => |p| try self.markType(p),
            else => {},
        }
    }

    fn visitBlock(self: *DcePass, block: *const ast.Block) anyerror!void {
        for (block.stmts) |stmt| {
            try self.visitStmt(stmt);
        }
    }

    fn visitStmt(self: *DcePass, stmt: *const ast.Stmt) anyerror!void {
        switch (stmt.kind) {
            .var_decl => |vd| {
                if (self.typed.var_decls.get(stmt)) |vi| try self.markType(vi.ty);
                try self.visitExpr(vd.init);
            },
            .return_stmt => |rs| {
                if (rs.value) |v| try self.visitExpr(v);
            },
            .if_stmt => |ifs| {
                try self.visitExpr(ifs.cond);
                try self.visitBlock(&ifs.then_block);
                if (ifs.else_branch) |eb| {
                    switch (eb) {
                        .block => |*b| try self.visitBlock(b),
                        .else_if => |elif| try self.visitStmt(elif),
                    }
                }
            },
            .while_stmt => |ws| {
                try self.visitExpr(ws.cond);
                try self.visitBlock(&ws.body);
            },
            .for_stmt => |fs| {
                try self.visitExpr(fs.iterable);
                try self.visitBlock(&fs.body);
            },
            .parallel_for => |fs| {
                self.reach.uses_parallel = true;
                try self.visitExpr(fs.iterable);
                try self.visitBlock(&fs.body);
            },
            .parallel_block => |*blk| {
                self.reach.uses_parallel = true;
                try self.visitBlock(blk);
            },
            .react_block => |*blk| {
                self.reach.uses_scratch_arena = true;
                try self.visitBlock(blk);
            },
            .view_block => |*blk| {
                self.reach.uses_ui = true;
                self.reach.uses_scratch_arena = true;
                try self.visitBlock(blk);
            },
            .window_block => |*wb| {
                self.reach.uses_ui = true;
                try self.visitExpr(wb.title);
                try self.visitExpr(wb.width);
                try self.visitExpr(wb.height);
                try self.visitBlock(&wb.body);
            },
            .unsafe_block => |*blk| try self.visitBlock(blk),
            .a11y_block => |*ab| {
                self.reach.uses_ui = true;
                try self.visitBlock(&ab.body);
            },
            .sync_stmt => {
                self.reach.uses_bg_runtime = true;
            },
            .comptime_assert => {},
            .match_stmt => |ms| {
                try self.visitExpr(ms.scrutinee);
                for (ms.arms) |*arm| {
                    switch (arm.body) {
                        .expr => |e| try self.visitExpr(e),
                        .block => |*b| try self.visitBlock(b),
                    }
                }
            },
            .assign_stmt => |as| {
                try self.visitExpr(as.target);
                try self.visitExpr(as.value);
            },
            .expr_stmt => |e| try self.visitExpr(e),
        }
    }

    fn visitExpr(self: *DcePass, expr: *const ast.Expr) anyerror!void {
        try self.markType(self.typed.getExprType(expr));
        switch (expr.kind) {
            .bg_expr => |inner| {
                self.reach.uses_bg_runtime = true;
                try self.visitExpr(inner);
            },
            .try_expr => |inner| try self.visitExpr(inner),
            .unary => |u| try self.visitExpr(u.operand),
            .binary => |b| {
                try self.visitExpr(b.left);
                try self.visitExpr(b.right);
            },
            .field_access => |fa| try self.visitExpr(fa.object),
            .index => |ix| {
                try self.visitExpr(ix.object);
                try self.visitExpr(ix.index);
            },
            .list_lit => |elems| {
                for (elems) |e| try self.visitExpr(e);
            },
            .struct_init => |si| {
                for (si.fields) |f| try self.visitExpr(f.value);
            },
            .call => |c| {
                if (self.typed.call_targets.get(expr)) |ct| {
                    switch (ct) {
                        .user_fn => |fname| try self.markFn(fname),
                        .extern_fn => |ename| {
                            try self.reach.extern_fns.put(ename, {});
                            if (self.typed.registry.extern_fns.get(ename)) |ef| {
                                if (ef.library) |lib| {
                                    try self.reach.linked_c_libs.put(lib, {});
                                }
                            }
                        },
                        .builtin_tcp_listener_bind,
                        .builtin_tcp_stream_connect,
                        .builtin_udp_socket_bind,
                        .builtin_http_get,
                        .builtin_http_post,
                        => self.reach.uses_net = true,
                        .builtin_audio_start, .builtin_audio_start_headless => self.reach.uses_audio = true,
                        .builtin_ui_panel,
                        .builtin_ui_end_panel,
                        .builtin_ui_label,
                        .builtin_ui_button,
                        .builtin_ui_input,
                        .builtin_ui_slider,
                        .builtin_ui_canvas,
                        .builtin_ui_a11y_count,
                        .builtin_ui_a11y_has,
                        .builtin_ui_layout_width,
                        .builtin_ui_layout_height,
                        => self.reach.uses_ui = true,
                        else => {},
                    }
                }
                if (c.callee.kind == .field_access) {
                    try self.visitExpr(c.callee.kind.field_access.object);
                }
                for (c.args) |arg| try self.visitExpr(arg.expr);
            },
            else => {},
        }
    }
};
