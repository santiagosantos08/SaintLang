const std = @import("std");
const span_mod = @import("span.zig");
const Span = span_mod.Span;
const Diagnostics = span_mod.Diagnostics;
const ast = @import("ast.zig");
const modules_mod = @import("modules.zig");
const ModuleId = modules_mod.ModuleId;
const LoadedProgram = modules_mod.LoadedProgram;
const types_mod = @import("types.zig");
const Type = types_mod.Type;
const TypeRegistry = types_mod.TypeRegistry;
const SymbolTable = types_mod.SymbolTable;
const VarInfo = types_mod.VarInfo;
const StructId = types_mod.StructId;
const EnumId = types_mod.EnumId;
const MachineId = types_mod.MachineId;
const VarId = types_mod.VarId;

pub const EnumVariantRef = struct {
    enum_id: ?EnumId, // null for Option/Result
    machine_id: ?MachineId = null,
    variant_name: []const u8,
    variant_index: usize,
};

pub const RangeBound = struct {
    min: i64,
    max: i64,
};

pub const CallTarget = union(enum) {
    user_fn: []const u8,
    extern_fn: []const u8,
    builtin_print,
    builtin_cmd,
    builtin_file_read_text,
    builtin_file_write_text,
    builtin_file_open,
    builtin_tcp_listener_bind,
    builtin_tcp_stream_connect,
    builtin_udp_socket_bind,
    builtin_http_get,
    builtin_http_post,
    builtin_audio_start,
    builtin_audio_start_headless,
    builtin_cli_parse: StructId,
    builtin_ui_panel,
    builtin_ui_end_panel,
    builtin_ui_label,
    builtin_ui_button,
    builtin_ui_input,
    builtin_ui_slider,
    builtin_ui_canvas,
    builtin_ui_a11y_count,
    builtin_ui_a11y_has,
    builtin_ui_layout_width,
    builtin_ui_layout_height,
    builtin_type_default: *const Type,
    builtin_container_new: *const Type,
    builtin_atomic_new: *const Type,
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
        list_to_owned,
        string_clone,
        string_len,
        string_trim,
        string_to_owned,
        string_as_cstr,
        cmd_pipe,
        cmd_output,
        cmd_spawn,
        file_read_text,
        file_write_text,
        file_close,
        process_wait,
        tcp_listener_port,
        tcp_listener_accept,
        tcp_listener_close,
        tcp_stream_read,
        tcp_stream_write,
        tcp_stream_close,
        udp_port,
        udp_send_to,
        udp_recv_from,
        udp_close,
        audio_frames_processed,
        audio_stop,
        map_insert,
        map_get,
        map_contains,
        map_remove,
        map_len,
        map_clone,
        set_insert,
        set_contains,
        set_remove,
        set_len,
        set_clone,
        slot_map_insert,
        slot_map_get,
        slot_map_remove,
        slot_map_len,
        slot_map_clone,
        graph_add_node,
        graph_add_edge,
        graph_remove_node,
        graph_get,
        graph_neighbors,
        graph_node_count,
        graph_clone,
        tree_add_root,
        tree_add_child,
        tree_parent,
        tree_children,
        tree_get,
        tree_remove,
        tree_clone,
        linked_list_push_back,
        linked_list_push_front,
        linked_list_pop_front,
        linked_list_pop_back,
        linked_list_get,
        linked_list_remove,
        linked_list_len,
        linked_list_clone,
        ring_buffer_push,
        ring_buffer_pop,
        ring_buffer_len,
        ring_buffer_is_empty,
        ring_buffer_is_full,
        channel_send,
        channel_recv,
        channel_try_recv,
        channel_close,
        atomic_load,
        atomic_store,
        atomic_fetch_add,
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
    machine_inits: std.AutoHashMap(*const ast.Expr, EnumVariantRef),
    match_arm_bindings: std.AutoHashMap(*const ast.MatchArm, []const VarInfo),
    all_vars: std.AutoHashMap(VarId, VarInfo),
    runtime_checks: std.AutoHashMap(*const ast.Expr, RangeBound),
    bg_bound_vars: std.AutoHashMap(VarId, *const Type), // maps bg target VarId -> inner T (where var has type Option<T>)
    module_names: std.AutoHashMap(ModuleId, []const u8),

    pub fn init(arena: std.mem.Allocator) !TypedProgram {
        return .{
            .registry = try TypeRegistry.init(arena),
            .expr_types = std.AutoHashMap(*const ast.Expr, *const Type).init(arena),
            .var_decls = std.AutoHashMap(*const ast.Stmt, VarInfo).init(arena),
            .param_vars = std.AutoHashMap(*const ast.Param, VarInfo).init(arena),
            .ident_refs = std.AutoHashMap(*const ast.Expr, VarInfo).init(arena),
            .call_targets = std.AutoHashMap(*const ast.Expr, CallTarget).init(arena),
            .enum_unit_vals = std.AutoHashMap(*const ast.Expr, EnumVariantRef).init(arena),
            .machine_inits = std.AutoHashMap(*const ast.Expr, EnumVariantRef).init(arena),
            .match_arm_bindings = std.AutoHashMap(*const ast.MatchArm, []const VarInfo).init(arena),
            .all_vars = std.AutoHashMap(VarId, VarInfo).init(arena),
            .runtime_checks = std.AutoHashMap(*const ast.Expr, RangeBound).init(arena),
            .bg_bound_vars = std.AutoHashMap(VarId, *const Type).init(arena),
            .module_names = std.AutoHashMap(ModuleId, []const u8).init(arena),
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
    current_module_id: ModuleId = 0,
    /// Tracks known integer bounds [min, max] for local variables.
    var_ranges: std.AutoHashMap(VarId, RangeBound),
    /// Tracks known current state index for local `machine` variables.
    machine_states: std.AutoHashMap(VarId, usize),
    /// Depth of enclosing `unsafe { ... }` blocks (> 0 allows raw_ptr deref, ptr arithmetic, extern calls).
    unsafe_depth: usize = 0,
    /// Depth of enclosing `view { ... }` blocks (> 0 requires `key` on `for` loops).
    view_depth: usize = 0,

    pub fn init(arena: std.mem.Allocator, diags: *Diagnostics, options: CheckerOptions) !Checker {
        return .{
            .arena = arena,
            .diags = diags,
            .typed = try TypedProgram.init(arena),
            .symbols = SymbolTable.init(arena),
            .options = options,
            .var_ranges = std.AutoHashMap(VarId, RangeBound).init(arena),
            .machine_states = std.AutoHashMap(VarId, usize).init(arena),
        };
    }

    pub fn deinit(self: *Checker) void {
        self.symbols.deinit();
    }

    /// Checks a single-module AST (M1 compatibility).
    pub fn check(self: *Checker, program: *const ast.Program) !void {
        const mod = modules_mod.Module{
            .id = 0,
            .name = "main",
            .file_path = "<input>",
            .program = program.*,
            .imported_modules = &.{},
        };
        const mods = [_]modules_mod.Module{mod};
        const loaded = LoadedProgram{ .modules = &mods, .root_id = 0 };
        try self.checkLoaded(&loaded);
    }

    /// Checks all loaded modules with cross-module `pub` visibility enforcement.
    pub fn checkLoaded(self: *Checker, loaded: *const LoadedProgram) !void {
        for (loaded.modules) |mod| {
            try self.typed.module_names.put(mod.id, mod.name);
        }

        // Pass 1a: Register struct, enum, and machine names across all modules.
        for (loaded.modules) |*mod| {
            self.current_module_id = mod.id;
            for (mod.program.decls) |*decl| {
                switch (decl.kind) {
                    .struct_decl => |*s| {
                        if (self.typed.registry.struct_by_name.contains(s.name)) {
                            self.diags.reportError(s.span, "duplicate struct definition '{s}'", .{s.name});
                            continue;
                        }
                        const id: StructId = @intCast(self.typed.registry.structs.items.len);
                        const cli_attr = if (decl.attr_full) |af|
                            if (std.mem.eql(u8, af.name, "cli")) af else null
                        else
                            null;
                        try self.typed.registry.structs.append(self.arena, .{
                            .id = id,
                            .module_id = mod.id,
                            .is_pub = decl.is_pub,
                            .cli_attr = cli_attr,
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
                            .module_id = mod.id,
                            .is_pub = decl.is_pub,
                            .name = e.name,
                            .variants = &.{},
                            .default_variant = null,
                            .span = e.span,
                        });
                        try self.typed.registry.enum_by_name.put(e.name, id);
                    },
                    .machine_decl => |*m| {
                        if (self.typed.registry.machine_by_name.contains(m.name)) {
                            self.diags.reportError(m.span, "duplicate machine definition '{s}'", .{m.name});
                            continue;
                        }
                        const id: MachineId = @intCast(self.typed.registry.machines.items.len);
                        try self.typed.registry.machines.append(self.arena, .{
                            .id = id,
                            .module_id = mod.id,
                            .is_pub = decl.is_pub,
                            .name = m.name,
                            .states = &.{},
                            .transitions = &.{},
                            .span = m.span,
                        });
                        try self.typed.registry.machine_by_name.put(m.name, id);
                    },
                    .fn_decl, .extern_block, .comptime_assert => {},
                }
            }
        }

        // Pass 1b: Resolve struct fields, enum variants, machine states/transitions, and fn signatures.
        for (loaded.modules) |*mod| {
            self.current_module_id = mod.id;
            for (mod.program.decls) |*decl| {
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
                                .arg_attr = f.attr,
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
                            const ev = try self.resolveVariantDef(v, is_default);
                            try variants.append(self.arena, ev);
                        }
                        self.typed.registry.enums.items[id].variants = try variants.toOwnedSlice(self.arena);
                        self.typed.registry.enums.items[id].default_variant = default_idx;
                    },
                    .machine_decl => |*m| {
                        const id = self.typed.registry.machine_by_name.get(m.name) orelse continue;
                        var states: std.ArrayList(types_mod.EnumVariantDef) = .empty;
                        for (m.states) |st| {
                            const sv = try self.resolveVariantDef(st, false);
                            try states.append(self.arena, sv);
                        }
                        const state_slice = try states.toOwnedSlice(self.arena);
                        self.typed.registry.machines.items[id].states = state_slice;

                        var trans: std.ArrayList(types_mod.TransitionPair) = .empty;
                        for (m.transitions) |tr| {
                            const from_idx = self.typed.registry.machines.items[id].findState(tr.from_state);
                            const to_idx = self.typed.registry.machines.items[id].findState(tr.to_state);
                            if (from_idx == null) {
                                self.diags.reportError(tr.span, "unknown state '{s}' in machine '{s}' transitions", .{ tr.from_state, m.name });
                                continue;
                            }
                            if (to_idx == null) {
                                self.diags.reportError(tr.span, "unknown state '{s}' in machine '{s}' transitions", .{ tr.to_state, m.name });
                                continue;
                            }
                            try trans.append(self.arena, .{
                                .from_idx = from_idx.?,
                                .to_idx = to_idx.?,
                                .span = tr.span,
                            });
                        }
                        self.typed.registry.machines.items[id].transitions = try trans.toOwnedSlice(self.arena);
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
                        const is_export_c = (decl.attr != null and std.mem.eql(u8, decl.attr.?, "export_c"));
                        const is_test = (decl.attr != null and std.mem.eql(u8, decl.attr.?, "test"));
                        try self.typed.registry.fns.put(f.name, .{
                            .module_id = mod.id,
                            .is_pub = decl.is_pub,
                            .is_export_c = is_export_c,
                            .is_test = is_test,
                            .name = f.name,
                            .params = try params.toOwnedSlice(self.arena),
                            .return_type = ret_ty,
                            .span = f.span,
                            .decl = f,
                        });
                    },
                    .extern_block => |*ex| {
                        for (ex.fns) |ef| {
                            var params: std.ArrayList(types_mod.FnParamDef) = .empty;
                            for (ef.params) |p| {
                                const ty = try self.resolveTypeExpr(p.type_expr);
                                try params.append(self.arena, .{
                                    .mode = p.mode,
                                    .name = p.name,
                                    .ty = ty,
                                    .span = p.span,
                                });
                            }
                            const ret_ty = if (ef.return_type) |rt|
                                try self.resolveTypeExpr(rt)
                            else
                                self.typed.registry.t_void;
                            try self.typed.registry.extern_fns.put(ef.name, .{
                                .module_id = mod.id,
                                .abi = ex.abi,
                                .library = ex.library,
                                .name = ef.name,
                                .params = try params.toOwnedSlice(self.arena),
                                .return_type = ret_ty,
                                .span = ef.span,
                            });
                        }
                    },
                    .comptime_assert => |cond| {
                        try self.checkComptimeAssert(cond);
                    },
                }
            }
        }

        // Pass 2: Type-check all function bodies.
        for (loaded.modules) |*mod| {
            self.current_module_id = mod.id;
            for (mod.program.decls) |*decl| {
                if (decl.kind == .fn_decl) {
                    try self.checkFnDecl(&decl.kind.fn_decl);
                }
            }
        }
    }

    fn resolveVariantDef(self: *Checker, v: ast.VariantDecl, is_default: bool) !types_mod.EnumVariantDef {
        var payload_types: std.ArrayList(*const Type) = .empty;
        var field_names: std.ArrayList([]const u8) = .empty;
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
                    try field_names.append(self.arena, f.name);
                }
            },
        }
        return .{
            .name = v.name,
            .is_default = is_default,
            .payload_types = try payload_types.toOwnedSlice(self.arena),
            .payload_field_names = try field_names.toOwnedSlice(self.arena),
            .span = v.span,
        };
    }

    fn checkVisibility(self: *Checker, target_mod: ModuleId, is_pub: bool, item_name: []const u8, span: Span) void {
        if (target_mod != self.current_module_id and !is_pub) {
            const mod_name = self.typed.module_names.get(target_mod) orelse "<module>";
            self.diags.reportError(span, "item '{s}' in module '{s}' is private; mark it 'pub' to access across modules", .{ item_name, mod_name });
        }
    }

    fn resolveTypeExpr(self: *Checker, te: *const ast.TypeExpr) anyerror!*const Type {
        const name = te.path[te.path.len - 1];

        if (std.mem.eql(u8, name, "void")) return self.typed.registry.t_void;
        if (std.mem.eql(u8, name, "bool")) return self.typed.registry.t_bool;
        if (std.mem.eql(u8, name, "char")) return self.typed.registry.t_char;
        if (std.mem.eql(u8, name, "string") or std.mem.eql(u8, name, "String")) return self.typed.registry.t_string;
        if (std.mem.eql(u8, name, "int")) {
            if (te.type_args.len == 1 and te.type_args[0] == .int_range) {
                const r = te.type_args[0].int_range;
                if (r.min > r.max) {
                    self.diags.reportError(te.span, "invalid range int<{d}..{d}>: min > max", .{ r.min, r.max });
                }
                return try self.typed.registry.makeRangeInt(r.min, r.max);
            }
            return self.typed.registry.t_i64;
        }
        if (std.mem.eql(u8, name, "i64")) return self.typed.registry.t_i64;
        if (std.mem.eql(u8, name, "i8")) return self.typed.registry.t_i8;
        if (std.mem.eql(u8, name, "i16")) return self.typed.registry.t_i16;
        if (std.mem.eql(u8, name, "i32")) return self.typed.registry.t_i32;
        if (std.mem.eql(u8, name, "u8")) return self.typed.registry.t_u8;
        if (std.mem.eql(u8, name, "u16")) return self.typed.registry.t_u16;
        if (std.mem.eql(u8, name, "u32")) return self.typed.registry.t_u32;
        if (std.mem.eql(u8, name, "u64")) return self.typed.registry.t_u64;
        if (std.mem.eql(u8, name, "f32")) return self.typed.registry.t_f32;
        if (std.mem.eql(u8, name, "f64")) return self.typed.registry.t_f64;
        if (std.mem.eql(u8, name, "Cmd")) return self.typed.registry.t_cmd;
        if (std.mem.eql(u8, name, "CmdOutput")) return self.typed.registry.t_cmd_output;
        if (std.mem.eql(u8, name, "Handle")) return self.typed.registry.t_handle_slot;
        if (std.mem.eql(u8, name, "NodeId")) return self.typed.registry.t_handle_node;
        if (std.mem.eql(u8, name, "EdgeId")) return self.typed.registry.t_handle_edge;
        if (std.mem.eql(u8, name, "TreeNode")) return self.typed.registry.t_handle_tree;
        if (std.mem.eql(u8, name, "ListNode")) return self.typed.registry.t_handle_list;

        if (std.mem.eql(u8, name, "File")) {
            if (te.type_args.len == 1 and te.type_args[0] == .type_expr) {
                const state_name = te.type_args[0].type_expr.path[0];
                if (std.mem.eql(u8, state_name, "Open")) return self.typed.registry.t_file_open;
            }
            return self.typed.registry.t_file;
        }
        if (std.mem.eql(u8, name, "Process")) {
            return self.typed.registry.t_process_running;
        }
        if (std.mem.eql(u8, name, "TcpListener")) return self.typed.registry.t_tcp_listener;
        if (std.mem.eql(u8, name, "TcpStream")) return self.typed.registry.t_tcp_stream_connected;
        if (std.mem.eql(u8, name, "UdpSocket")) return self.typed.registry.t_udp_socket;
        if (std.mem.eql(u8, name, "AudioStream")) return self.typed.registry.t_audio_stream_running;
        if (std.mem.eql(u8, name, "raw_ptr")) {
            const elem = try self.expectTypeArg(te, 0, "raw_ptr<T>");
            return try self.typed.registry.makeRawPtr(elem);
        }

        if (std.mem.eql(u8, name, "List")) {
            const elem = try self.expectTypeArg(te, 0, "List<T>");
            return try self.typed.registry.makeList(elem);
        }
        if (std.mem.eql(u8, name, "Option")) {
            const inner = try self.expectTypeArg(te, 0, "Option<T>");
            return try self.typed.registry.makeOption(inner);
        }
        if (std.mem.eql(u8, name, "Result")) {
            const ok = try self.expectTypeArg(te, 0, "Result<T, E>");
            const err = try self.expectTypeArg(te, 1, "Result<T, E>");
            return try self.typed.registry.makeResult(ok, err);
        }
        if (std.mem.eql(u8, name, "Map")) {
            const k = try self.expectTypeArg(te, 0, "Map<K, V>");
            const v = try self.expectTypeArg(te, 1, "Map<K, V>");
            return try self.typed.registry.makeMap(k, v);
        }
        if (std.mem.eql(u8, name, "Set")) {
            const elem = try self.expectTypeArg(te, 0, "Set<T>");
            return try self.typed.registry.makeSet(elem);
        }
        if (std.mem.eql(u8, name, "SlotMap")) {
            const elem = try self.expectTypeArg(te, 0, "SlotMap<T>");
            return try self.typed.registry.makeSlotMap(elem);
        }
        if (std.mem.eql(u8, name, "Graph")) {
            const n = try self.expectTypeArg(te, 0, "Graph<N, E>");
            const e = try self.expectTypeArg(te, 1, "Graph<N, E>");
            return try self.typed.registry.makeGraph(n, e);
        }
        if (std.mem.eql(u8, name, "Tree")) {
            const elem = try self.expectTypeArg(te, 0, "Tree<T>");
            return try self.typed.registry.makeTree(elem);
        }
        if (std.mem.eql(u8, name, "LinkedList")) {
            const elem = try self.expectTypeArg(te, 0, "LinkedList<T>");
            return try self.typed.registry.makeLinkedList(elem);
        }
        if (std.mem.eql(u8, name, "RingBuffer")) {
            if (te.type_args.len != 2 or te.type_args[0] != .type_expr or te.type_args[1] != .int_const) {
                self.diags.reportError(te.span, "RingBuffer<T, N> expects a type and a positive integer capacity", .{});
                return self.typed.registry.t_error;
            }
            const elem = try self.resolveTypeExpr(te.type_args[0].type_expr);
            const cap_i = te.type_args[1].int_const;
            if (cap_i <= 0) {
                self.diags.reportError(te.span, "RingBuffer capacity must be > 0", .{});
                return self.typed.registry.t_error;
            }
            return try self.typed.registry.makeRingBuffer(elem, @intCast(cap_i));
        }
        if (std.mem.eql(u8, name, "Channel")) {
            const elem = try self.expectTypeArg(te, 0, "Channel<T>");
            return try self.typed.registry.makeChannel(elem);
        }
        if (std.mem.eql(u8, name, "Atomic")) {
            const elem = try self.expectTypeArg(te, 0, "Atomic<T>");
            return try self.typed.registry.makeAtomic(elem);
        }

        if (self.typed.registry.struct_by_name.get(name)) |sid| {
            const sdef = self.typed.registry.structs.items[sid];
            self.checkVisibility(sdef.module_id, sdef.is_pub, sdef.name, te.span);
            return try self.typed.registry.makeStructType(sid);
        }
        if (self.typed.registry.enum_by_name.get(name)) |eid| {
            const edef = self.typed.registry.enums.items[eid];
            self.checkVisibility(edef.module_id, edef.is_pub, edef.name, te.span);
            return try self.typed.registry.makeEnumType(eid);
        }
        if (self.typed.registry.machine_by_name.get(name)) |mid| {
            const mdef = self.typed.registry.machines.items[mid];
            self.checkVisibility(mdef.module_id, mdef.is_pub, mdef.name, te.span);
            return try self.typed.registry.makeMachineType(mid);
        }

        self.diags.reportError(te.span, "unknown type '{s}'", .{name});
        return self.typed.registry.t_error;
    }

    fn expectTypeArg(self: *Checker, te: *const ast.TypeExpr, idx: usize, label: []const u8) !*const Type {
        if (idx >= te.type_args.len or te.type_args[idx] != .type_expr) {
            self.diags.reportError(te.span, "{s} missing type argument at position {d}", .{ label, idx });
            return self.typed.registry.t_error;
        }
        return try self.resolveTypeExpr(te.type_args[idx].type_expr);
    }

    fn checkFnDecl(self: *Checker, f: *const ast.FnDecl) !void {
        const fn_def = self.typed.registry.fns.get(f.name) orelse return;
        const prev_ret = self.current_fn_ret;
        self.current_fn_ret = fn_def.return_type;
        defer self.current_fn_ret = prev_ret;

        self.var_ranges.clearRetainingCapacity();
        self.machine_states.clearRetainingCapacity();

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
            if (param_def.ty.* == .range_int_t) {
                try self.var_ranges.put(vinfo.id, .{
                    .min = param_def.ty.range_int_t.min,
                    .max = param_def.ty.range_int_t.max,
                });
            }
        }

        for (f.requires_clauses) |req| {
            const rty = try self.checkExpr(req, self.typed.registry.t_bool);
            if (rty.* != .bool_t and rty.* != .error_t) {
                self.diags.reportError(req.span, "'requires(...)' condition must be bool", .{});
            }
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
                    } else if (exp.* == .range_int_t) {
                        const has_rc = (stmt.attr != null and std.mem.eql(u8, stmt.attr.?, "runtime_check")) or
                            (vd.init.attr != null and std.mem.eql(u8, vd.init.attr.?, "runtime_check"));
                        try self.verifyRangeBound(vd.init, exp.range_int_t.min, exp.range_int_t.max, has_rc);
                    }
                } else if (final_ty.* == .void_t) {
                    self.diags.reportError(vd.init.span, "cannot assign void expression to variable '{s}'", .{vd.name});
                }

                var vinfo = try self.symbols.define(vd.name, final_ty, vd.is_mut, null, false, stmt.span);
                if (vd.init.kind == .bg_expr) {
                    vinfo.is_bg_bound = true;
                    const inner_t = if (final_ty.* == .option_t) final_ty.option_t else final_ty;
                    try self.typed.bg_bound_vars.put(vinfo.id, inner_t);
                }
                try self.typed.var_decls.put(stmt, vinfo);
                try self.typed.all_vars.put(vinfo.id, vinfo);

                // Track local range bounds.
                if (final_ty.* == .range_int_t) {
                    try self.var_ranges.put(vinfo.id, .{ .min = final_ty.range_int_t.min, .max = final_ty.range_int_t.max });
                } else if (self.evalExprRange(vd.init)) |rng| {
                    try self.var_ranges.put(vinfo.id, rng);
                }

                // Track initial state of machine variables.
                if (final_ty.* == .machine_t) {
                    if (self.getMachineStateIndex(vd.init)) |sidx| {
                        try self.machine_states.put(vinfo.id, sidx);
                    }
                }
            },
            .return_stmt => |rs| {
                const expected = self.current_fn_ret orelse self.typed.registry.t_void;
                if (rs.value) |val| {
                    const got = try self.checkExpr(val, expected);
                    if (!Type.eql(expected, got)) {
                        const exp_s = try self.typed.registry.formatType(expected, self.arena);
                        const got_s = try self.typed.registry.formatType(got, self.arena);
                        self.diags.reportError(val.span, "return type mismatch: expected {s}, found {s}", .{ exp_s, got_s });
                    } else if (expected.* == .range_int_t) {
                        const has_rc = (stmt.attr != null and std.mem.eql(u8, stmt.attr.?, "runtime_check")) or
                            (val.attr != null and std.mem.eql(u8, val.attr.?, "runtime_check"));
                        try self.verifyRangeBound(val, expected.range_int_t.min, expected.range_int_t.max, has_rc);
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
                if (self.view_depth > 0 and fs.key_expr == null) {
                    self.diags.reportError(stmt.span, "dynamic 'for' loop inside 'view' block requires a 'key' expression (e.g. `for item in list key item.id`)", .{});
                }
                try self.checkForLoop(stmt, &fs);
            },
            .parallel_for => |fs| {
                try self.checkForLoop(stmt, &fs);
            },
            .parallel_block => |*blk| {
                try self.checkBlock(blk);
            },
            .react_block => |*blk| {
                try self.checkBlock(blk);
            },
            .unsafe_block => |*blk| {
                self.unsafe_depth += 1;
                defer self.unsafe_depth -= 1;
                try self.checkBlock(blk);
            },
            .window_block => |*wb| {
                _ = try self.checkExpr(wb.title, self.typed.registry.t_string);
                _ = try self.checkExpr(wb.width, self.typed.registry.t_i64);
                _ = try self.checkExpr(wb.height, self.typed.registry.t_i64);
                try self.checkBlock(&wb.body);
            },
            .view_block => |*blk| {
                self.view_depth += 1;
                defer self.view_depth -= 1;
                try self.checkBlock(blk);
            },
            .a11y_block => |*ab| {
                try self.checkBlock(&ab.body);
            },
            .sync_stmt => {},
            .comptime_assert => |cond| {
                try self.checkComptimeAssert(cond);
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

                // Contract range check on assignment to int<min..max>.
                if (target_ty.* == .range_int_t) {
                    const has_rc = (stmt.attr != null and std.mem.eql(u8, stmt.attr.?, "runtime_check")) or
                        (as.value.attr != null and std.mem.eql(u8, as.value.attr.?, "runtime_check"));
                    try self.verifyRangeBound(as.value, target_ty.range_int_t.min, target_ty.range_int_t.max, has_rc);
                }

                // Track bg binding on assignment `x = bg expr`.
                if (as.value.kind == .bg_expr and as.target.kind == .path) {
                    if (self.typed.ident_refs.get(as.target)) |vi| {
                        const inner_t = if (target_ty.* == .option_t) target_ty.option_t else target_ty;
                        try self.typed.bg_bound_vars.put(vi.id, inner_t);
                    }
                }

                // Verify machine state transitions!
                if (as.op == .assign and target_ty.* == .machine_t and as.target.kind == .path) {
                    if (self.typed.ident_refs.get(as.target)) |vi| {
                        const mid = target_ty.machine_t;
                        const mdef = &self.typed.registry.machines.items[mid];
                        if (self.getMachineStateIndex(as.value)) |next_idx| {
                            if (self.machine_states.get(vi.id)) |cur_idx| {
                                if (!mdef.isTransitionAllowed(cur_idx, next_idx)) {
                                    self.diags.reportError(stmt.span, "illegal state transition '{s}' -> '{s}' in machine '{s}'", .{
                                        mdef.states[cur_idx].name,
                                        mdef.states[next_idx].name,
                                        mdef.name,
                                    });
                                }
                            }
                            try self.machine_states.put(vi.id, next_idx);
                        } else {
                            _ = self.machine_states.remove(vi.id);
                        }
                    }
                }
            },
            .expr_stmt => |e| {
                _ = try self.checkExpr(e, null);
            },
        }
    }

    fn checkForLoop(self: *Checker, stmt: *const ast.Stmt, fs: *const ast.Stmt.ForStmt) !void {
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
        if (fs.key_expr) |ke| {
            _ = try self.checkExpr(ke, null);
        }
        for (fs.body.stmts) |s| {
            try self.checkStmt(s);
        }
    }

    // -------------------------------------------------------------------------
    // Contracts: Comptime Assert & Range Analysis
    // -------------------------------------------------------------------------

    fn checkComptimeAssert(self: *Checker, cond: *const ast.Expr) !void {
        const cty = try self.checkExpr(cond, self.typed.registry.t_bool);
        if (cty.* != .bool_t and cty.* != .error_t) {
            self.diags.reportError(cond.span, "comptime assert condition must be bool", .{});
            return;
        }
        if (self.evalConstBool(cond)) |val| {
            if (!val) {
                self.diags.reportError(cond.span, "comptime assertion failed", .{});
            }
        } else {
            self.diags.reportError(cond.span, "comptime assert condition must be a compile-time constant expression", .{});
        }
    }

    fn evalConstInt(self: *const Checker, expr: *const ast.Expr) ?i64 {
        return switch (expr.kind) {
            .int_lit => |n| n,
            .unary => |u| if (u.op == .neg) blk: {
                const v = self.evalConstInt(u.operand) orelse return null;
                break :blk -v;
            } else null,
            .binary => |b| blk: {
                const l = self.evalConstInt(b.left) orelse return null;
                const r = self.evalConstInt(b.right) orelse return null;
                break :blk switch (b.op) {
                    .add => l + r,
                    .sub => l - r,
                    .mul => l * r,
                    .div => if (r != 0) @divTrunc(l, r) else null,
                    .mod => if (r != 0) @rem(l, r) else null,
                    else => null,
                };
            },
            else => null,
        };
    }

    fn evalConstBool(self: *const Checker, expr: *const ast.Expr) ?bool {
        return switch (expr.kind) {
            .bool_lit => |b| b,
            .unary => |u| if (u.op == .not) blk: {
                const v = self.evalConstBool(u.operand) orelse return null;
                break :blk !v;
            } else null,
            .binary => |b| switch (b.op) {
                .and_op => (self.evalConstBool(b.left) orelse return null) and (self.evalConstBool(b.right) orelse return null),
                .or_op => (self.evalConstBool(b.left) orelse return null) or (self.evalConstBool(b.right) orelse return null),
                .lt => (self.evalConstInt(b.left) orelse return null) < (self.evalConstInt(b.right) orelse return null),
                .lt_eq => (self.evalConstInt(b.left) orelse return null) <= (self.evalConstInt(b.right) orelse return null),
                .gt => (self.evalConstInt(b.left) orelse return null) > (self.evalConstInt(b.right) orelse return null),
                .gt_eq => (self.evalConstInt(b.left) orelse return null) >= (self.evalConstInt(b.right) orelse return null),
                .eq => blk: {
                    if (self.evalConstInt(b.left)) |li| {
                        if (self.evalConstInt(b.right)) |ri| break :blk li == ri;
                    }
                    if (self.evalConstBool(b.left)) |lb| {
                        if (self.evalConstBool(b.right)) |rb| break :blk lb == rb;
                    }
                    break :blk null;
                },
                .neq => blk: {
                    if (self.evalConstInt(b.left)) |li| {
                        if (self.evalConstInt(b.right)) |ri| break :blk li != ri;
                    }
                    if (self.evalConstBool(b.left)) |lb| {
                        if (self.evalConstBool(b.right)) |rb| break :blk lb != rb;
                    }
                    break :blk null;
                },
                else => null,
            },
            else => null,
        };
    }

    fn evalExprRange(self: *const Checker, expr: *const ast.Expr) ?RangeBound {
        if (self.evalConstInt(expr)) |c| {
            return .{ .min = c, .max = c };
        }
        switch (expr.kind) {
            .path => {
                if (self.typed.ident_refs.get(expr)) |vi| {
                    if (self.var_ranges.get(vi.id)) |r| return r;
                    if (vi.ty.* == .range_int_t) {
                        return .{ .min = vi.ty.range_int_t.min, .max = vi.ty.range_int_t.max };
                    }
                }
                return null;
            },
            .binary => |b| {
                const lr = self.evalExprRange(b.left) orelse return null;
                const rr = self.evalExprRange(b.right) orelse return null;
                return switch (b.op) {
                    .add => .{ .min = lr.min +| rr.min, .max = lr.max +| rr.max },
                    .sub => .{ .min = lr.min -| rr.max, .max = lr.max -| rr.min },
                    else => null,
                };
            },
            else => return null,
        }
    }

    fn verifyRangeBound(self: *Checker, expr: *const ast.Expr, min: i64, max: i64, has_runtime_check: bool) !void {
        if (self.evalExprRange(expr)) |rng| {
            if (rng.min >= min and rng.max <= max) {
                return; // Proven statically!
            }
            if (!has_runtime_check) {
                self.diags.reportError(expr.span, "range contract violated: value [{d}..{d}] is outside int<{d}..{d}>", .{ rng.min, rng.max, min, max });
                return;
            }
        } else if (!has_runtime_check) {
            self.diags.reportError(expr.span, "cannot prove value is within int<{d}..{d}> at compile time (annotate with @runtime_check to emit a runtime bounds check)", .{ min, max });
            return;
        }
        try self.typed.runtime_checks.put(expr, .{ .min = min, .max = max });
    }

    fn getMachineStateIndex(self: *const Checker, expr: *const ast.Expr) ?usize {
        if (self.typed.enum_unit_vals.get(expr)) |ev| {
            if (ev.machine_id != null) return ev.variant_index;
        }
        if (self.typed.machine_inits.get(expr)) |ev| {
            if (ev.machine_id != null) return ev.variant_index;
        }
        if (self.typed.call_targets.get(expr)) |ct| {
            if (ct == .enum_variant and ct.enum_variant.machine_id != null) {
                return ct.enum_variant.variant_index;
            }
        }
        return null;
    }

    // -------------------------------------------------------------------------
    // Match Statement & Exhaustiveness
    // -------------------------------------------------------------------------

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
                .wildcard => has_wildcard = true,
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
                            try self.checkVariantPattern(edef.name, edef.variants, pp, arm.pattern.span, &covered_variants, &bindings);
                        },
                        .machine_t => |mid| {
                            const mdef = self.typed.registry.machines.items[mid];
                            try self.checkVariantPattern(mdef.name, mdef.states, pp, arm.pattern.span, &covered_variants, &bindings);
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
                .expr => |e| _ = try self.checkExpr(e, null),
                .block => |*b| {
                    for (b.stmts) |s| try self.checkStmt(s);
                },
            }
        }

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
                .machine_t => |mid| {
                    const mdef = self.typed.registry.machines.items[mid];
                    for (mdef.states) |st| {
                        if (!covered_variants.contains(st.name)) {
                            self.diags.reportError(span, "non-exhaustive match on machine '{s}': missing state '{s}'", .{ mdef.name, st.name });
                        }
                    }
                },
                .option_t => {
                    if (!covered_variants.contains("Some")) self.diags.reportError(span, "non-exhaustive match on Option: missing 'Some'", .{});
                    if (!covered_variants.contains("None")) self.diags.reportError(span, "non-exhaustive match on Option: missing 'None'", .{});
                },
                .result_t => {
                    if (!covered_variants.contains("Ok")) self.diags.reportError(span, "non-exhaustive match on Result: missing 'Ok'", .{});
                    if (!covered_variants.contains("Err")) self.diags.reportError(span, "non-exhaustive match on Result: missing 'Err'", .{});
                },
                .bool_t => {
                    if (!covered_true or !covered_false) {
                        self.diags.reportError(span, "non-exhaustive match on bool: missing '{s}'", .{if (!covered_true) "true" else "false"});
                    }
                },
                .error_t => {},
                else => self.diags.reportError(span, "non-exhaustive match: add a wildcard '_' arm", .{}),
            }
        }
    }

    fn checkVariantPattern(
        self: *Checker,
        type_name: []const u8,
        variants: []const types_mod.EnumVariantDef,
        pp: ast.Pattern.PathPattern,
        span: Span,
        covered: *std.StringHashMap(void),
        bindings: *std.ArrayList(VarInfo),
    ) !void {
        const vname = pp.path[pp.path.len - 1];
        if (pp.path.len == 2 and !std.mem.eql(u8, pp.path[0], type_name)) {
            self.diags.reportError(span, "pattern type '{s}' does not match '{s}'", .{ pp.path[0], type_name });
        }
        var found: ?types_mod.EnumVariantDef = null;
        for (variants) |v| {
            if (std.mem.eql(u8, v.name, vname)) {
                found = v;
                break;
            }
        }
        if (found) |v| {
            try covered.put(v.name, {});
            if (pp.bindings.len != v.payload_types.len) {
                self.diags.reportError(span, "variant '{s}' expects {d} binding(s), found {d}", .{ v.name, v.payload_types.len, pp.bindings.len });
            } else {
                for (pp.bindings, v.payload_types) |bname, bty| {
                    const bi = try self.symbols.define(bname, bty, false, null, false, span);
                    try bindings.append(self.arena, bi);
                    try self.typed.all_vars.put(bi.id, bi);
                }
            }
        } else {
            self.diags.reportError(span, "type '{s}' has no variant/state '{s}'", .{ type_name, vname });
        }
    }

    // -------------------------------------------------------------------------
    // Expression Checking
    // -------------------------------------------------------------------------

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
                    if (exp.* == .range_int_t) return self.typed.registry.t_i64;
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
            .bg_expr => |inner| {
                const inner_exp = if (expected != null and expected.?.* == .option_t) expected.?.option_t else null;
                const inner_ty = try self.checkExpr(inner, inner_exp);
                if (inner_ty.* == .option_t) return inner_ty;
                return try self.typed.registry.makeOption(inner_ty);
            },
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
                        self.checkVisibility(edef.module_id, edef.is_pub, edef.name, expr.span);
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
                    if (self.typed.registry.machine_by_name.get(type_name)) |mid| {
                        const mdef = self.typed.registry.machines.items[mid];
                        self.checkVisibility(mdef.module_id, mdef.is_pub, mdef.name, expr.span);
                        for (mdef.states, 0..) |st, idx| {
                            if (std.mem.eql(u8, st.name, member)) {
                                if (st.payload_types.len != 0) {
                                    self.diags.reportError(expr.span, "machine state '{s}::{s}' requires fields", .{ type_name, member });
                                }
                                try self.typed.enum_unit_vals.put(expr, .{
                                    .enum_id = null,
                                    .machine_id = mid,
                                    .variant_name = st.name,
                                    .variant_index = idx,
                                });
                                return try self.typed.registry.makeMachineType(mid);
                            }
                        }
                        self.diags.reportError(expr.span, "machine '{s}' has no state '{s}'", .{ type_name, member });
                        return self.typed.registry.t_error;
                    }
                    self.diags.reportError(expr.span, "unknown path '{s}::{s}'", .{ type_name, member });
                    return self.typed.registry.t_error;
                }
                self.diags.reportError(expr.span, "unsupported path expression", .{});
                return self.typed.registry.t_error;
            },
            .struct_init => |si| {
                // Check if this is a machine state struct init: `Machine::State { field: val }`.
                if (si.path.len == 2) {
                    if (self.typed.registry.machine_by_name.get(si.path[0])) |mid| {
                        const mdef = self.typed.registry.machines.items[mid];
                        self.checkVisibility(mdef.module_id, mdef.is_pub, mdef.name, expr.span);
                        const st_idx = mdef.findState(si.path[1]) orelse {
                            self.diags.reportError(expr.span, "machine '{s}' has no state '{s}'", .{ mdef.name, si.path[1] });
                            return self.typed.registry.t_error;
                        };
                        const st = mdef.states[st_idx];
                        for (si.fields) |fi| {
                            var found_idx: ?usize = null;
                            for (st.payload_field_names, 0..) |fnm, idx| {
                                if (std.mem.eql(u8, fnm, fi.name)) {
                                    found_idx = idx;
                                    break;
                                }
                            }
                            if (found_idx) |idx| {
                                const vty = try self.checkExpr(fi.value, st.payload_types[idx]);
                                if (!Type.eql(st.payload_types[idx], vty)) {
                                    self.diags.reportError(fi.value.span, "type mismatch for field '{s}' in state '{s}::{s}'", .{ fi.name, mdef.name, st.name });
                                }
                            } else {
                                self.diags.reportError(fi.span, "state '{s}::{s}' has no field '{s}'", .{ mdef.name, st.name, fi.name });
                            }
                        }
                        try self.typed.machine_inits.put(expr, .{
                            .enum_id = null,
                            .machine_id = mid,
                            .variant_name = st.name,
                            .variant_index = st_idx,
                        });
                        return try self.typed.registry.makeMachineType(mid);
                    }
                }

                const sname = si.path[si.path.len - 1];
                const sid = self.typed.registry.struct_by_name.get(sname) orelse {
                    self.diags.reportError(expr.span, "unknown struct '{s}'", .{sname});
                    return self.typed.registry.t_error;
                };
                const sdef = self.typed.registry.structs.items[sid];
                self.checkVisibility(sdef.module_id, sdef.is_pub, sdef.name, expr.span);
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
                    if (elem_expected) |ee| return try self.typed.registry.makeList(ee);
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
            .call => |c| return try self.checkCall(expr, c.callee, c.args, expected),
            .field_access => |fa| {
                const obj_ty = try self.checkExpr(fa.object, null);
                switch (obj_ty.*) {
                    .struct_t => |sid| {
                        const sdef = self.typed.registry.structs.items[sid];
                        for (sdef.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, fa.field)) return sf.ty;
                        }
                        self.diags.reportError(expr.span, "struct '{s}' has no field '{s}'", .{ sdef.name, fa.field });
                        return self.typed.registry.t_error;
                    },
                    .cmd_output_t => {
                        if (std.mem.eql(u8, fa.field, "stdout") or std.mem.eql(u8, fa.field, "stderr")) return self.typed.registry.t_string;
                        if (std.mem.eql(u8, fa.field, "status")) return self.typed.registry.t_i64;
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
                if (obj_ty.* == .list_t) return obj_ty.list_t;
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
                    .deref => {
                        if (self.unsafe_depth == 0) {
                            self.diags.reportError(expr.span, "raw_ptr dereference is only allowed inside an 'unsafe' block", .{});
                        }
                        if (op_ty.* == .raw_ptr_t) return op_ty.raw_ptr_t;
                        if (op_ty.* != .error_t) {
                            self.diags.reportError(expr.span, "cannot dereference non-pointer type", .{});
                        }
                        return self.typed.registry.t_error;
                    },
                    .addr_of => {
                        return try self.typed.registry.makeRawPtr(op_ty);
                    },
                }
            },
            .binary => |b| {
                const lt = try self.checkExpr(b.left, null);
                const rt = try self.checkExpr(b.right, lt);
                switch (b.op) {
                    .add => {
                        if (lt.* == .raw_ptr_t and rt.isInt()) {
                            if (self.unsafe_depth == 0) {
                                self.diags.reportError(expr.span, "raw_ptr pointer arithmetic is only allowed inside an 'unsafe' block", .{});
                            }
                            return lt;
                        }
                        if (lt.* == .string_t and rt.* == .string_t) return self.typed.registry.t_string;
                        if (!lt.isNumeric() and lt.* != .error_t) {
                            self.diags.reportError(expr.span, "'+' requires numeric or string operands", .{});
                        } else if (!Type.eql(lt, rt)) {
                            self.diags.reportError(expr.span, "operand type mismatch for '+'", .{});
                        }
                        return if (lt.* == .range_int_t) self.typed.registry.t_i64 else lt;
                    },
                    .sub, .mul, .div, .mod => {
                        if (!lt.isNumeric() and lt.* != .error_t) {
                            self.diags.reportError(expr.span, "arithmetic operator requires numeric operands", .{});
                        } else if (!Type.eql(lt, rt)) {
                            self.diags.reportError(expr.span, "operand type mismatch in arithmetic expression", .{});
                        }
                        return if (lt.* == .range_int_t) self.typed.registry.t_i64 else lt;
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
        if (callee.kind == .field_access) {
            const fa = callee.kind.field_access;
            const obj_ty = try self.checkExpr(fa.object, null);
            return try self.checkMethodCall(call_expr, fa.object, obj_ty, fa.field, args);
        }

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

                if (self.typed.registry.fns.get(name)) |fn_def| {
                    return try self.checkUserFnCall(call_expr, fn_def, args);
                }

                if (self.typed.registry.extern_fns.get(name)) |ef| {
                    if (self.unsafe_depth == 0) {
                        self.diags.reportError(call_expr.span, "calling extern \"C\" function '{s}' requires an 'unsafe' block", .{name});
                    }
                    if (args.len != ef.params.len) {
                        self.diags.reportError(call_expr.span, "extern fn '{s}' expects {d} argument(s), found {d}", .{ name, ef.params.len, args.len });
                    } else {
                        for (args, ef.params) |arg, param| {
                            const aty = try self.checkExpr(arg.expr, param.ty);
                            if (!Type.eql(param.ty, aty)) {
                                self.diags.reportError(arg.span, "argument type mismatch in extern call '{s}'", .{name});
                            }
                        }
                    }
                    try self.typed.call_targets.put(call_expr, .{ .extern_fn = name });
                    return ef.return_type;
                }

                // Built-in HTTP & UI widget functions
                if (std.mem.eql(u8, name, "http_get")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                    try self.typed.call_targets.put(call_expr, .builtin_http_get);
                    return try self.typed.registry.makeResult(self.typed.registry.t_string, self.typed.registry.t_string);
                }
                if (std.mem.eql(u8, name, "http_post")) {
                    if (args.len == 2) {
                        _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                        _ = try self.checkExpr(args[1].expr, self.typed.registry.t_string);
                    }
                    try self.typed.call_targets.put(call_expr, .builtin_http_post);
                    return try self.typed.registry.makeResult(self.typed.registry.t_string, self.typed.registry.t_string);
                }
                if (std.mem.eql(u8, name, "panel")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                    try self.typed.call_targets.put(call_expr, .builtin_ui_panel);
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, name, "end_panel")) {
                    try self.typed.call_targets.put(call_expr, .builtin_ui_end_panel);
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, name, "label")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                    try self.typed.call_targets.put(call_expr, .builtin_ui_label);
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, name, "button")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                    try self.typed.call_targets.put(call_expr, .builtin_ui_button);
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, name, "input")) {
                    if (args.len == 2) {
                        _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                        _ = try self.checkExpr(args[1].expr, self.typed.registry.t_string);
                    }
                    try self.typed.call_targets.put(call_expr, .builtin_ui_input);
                    return self.typed.registry.t_string;
                }
                if (std.mem.eql(u8, name, "slider")) {
                    if (args.len == 4) {
                        _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                        _ = try self.checkExpr(args[1].expr, self.typed.registry.t_f64);
                        _ = try self.checkExpr(args[2].expr, self.typed.registry.t_f64);
                        _ = try self.checkExpr(args[3].expr, self.typed.registry.t_f64);
                    }
                    try self.typed.call_targets.put(call_expr, .builtin_ui_slider);
                    return self.typed.registry.t_f64;
                }
                if (std.mem.eql(u8, name, "canvas")) {
                    if (args.len == 2) {
                        _ = try self.checkExpr(args[0].expr, self.typed.registry.t_f64);
                        _ = try self.checkExpr(args[1].expr, self.typed.registry.t_f64);
                    }
                    try self.typed.call_targets.put(call_expr, .builtin_ui_canvas);
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, name, "a11y_node_count")) {
                    try self.typed.call_targets.put(call_expr, .builtin_ui_a11y_count);
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, name, "a11y_has_node")) {
                    if (args.len == 2) {
                        _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                        _ = try self.checkExpr(args[1].expr, self.typed.registry.t_string);
                    }
                    try self.typed.call_targets.put(call_expr, .builtin_ui_a11y_has);
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, name, "ui_layout_width")) {
                    try self.typed.call_targets.put(call_expr, .builtin_ui_layout_width);
                    return self.typed.registry.t_f64;
                }
                if (std.mem.eql(u8, name, "ui_layout_height")) {
                    try self.typed.call_targets.put(call_expr, .builtin_ui_layout_height);
                    return self.typed.registry.t_f64;
                }

                self.diags.reportError(callee.span, "undefined function '{s}'", .{name});
                return self.typed.registry.t_error;
            } else if (segs.len == 2) {
                const lhs = segs[0];
                const rhs = segs[1];

                // File::read_text / File::write_text / File::open
                if (std.mem.eql(u8, lhs, "File")) {
                    if (std.mem.eql(u8, rhs, "read_text")) {
                        if (args.len != 1) {
                            self.diags.reportError(call_expr.span, "File::read_text(path) expects 1 argument", .{});
                        } else {
                            _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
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
                    if (std.mem.eql(u8, rhs, "open")) {
                        if (args.len != 1) {
                            self.diags.reportError(call_expr.span, "File::open(path) expects 1 argument", .{});
                        } else {
                            _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                        }
                        try self.typed.call_targets.put(call_expr, .builtin_file_open);
                        return try self.typed.registry.makeResult(self.typed.registry.t_file_open, self.typed.registry.t_string);
                    }
                }

                // Networking constructors
                if (std.mem.eql(u8, lhs, "TcpListener") and std.mem.eql(u8, rhs, "bind")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                    try self.typed.call_targets.put(call_expr, .builtin_tcp_listener_bind);
                    return try self.typed.registry.makeResult(self.typed.registry.t_tcp_listener, self.typed.registry.t_string);
                }
                if (std.mem.eql(u8, lhs, "TcpStream") and std.mem.eql(u8, rhs, "connect")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                    try self.typed.call_targets.put(call_expr, .builtin_tcp_stream_connect);
                    return try self.typed.registry.makeResult(self.typed.registry.t_tcp_stream_connected, self.typed.registry.t_string);
                }
                if (std.mem.eql(u8, lhs, "UdpSocket") and std.mem.eql(u8, rhs, "bind")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                    try self.typed.call_targets.put(call_expr, .builtin_udp_socket_bind);
                    return try self.typed.registry.makeResult(self.typed.registry.t_udp_socket, self.typed.registry.t_string);
                }

                // Audio constructors
                if (std.mem.eql(u8, lhs, "AudioStream")) {
                    if (std.mem.eql(u8, rhs, "start_headless")) {
                        if (args.len == 1) _ = try self.checkExpr(args[0].expr, null);
                        try self.typed.call_targets.put(call_expr, .builtin_audio_start_headless);
                        return try self.typed.registry.makeResult(self.typed.registry.t_audio_stream_running, self.typed.registry.t_string);
                    }
                    if (std.mem.eql(u8, rhs, "start")) {
                        if (args.len == 2) {
                            _ = try self.checkExpr(args[0].expr, self.typed.registry.t_i64);
                            _ = try self.checkExpr(args[1].expr, null);
                        }
                        try self.typed.call_targets.put(call_expr, .builtin_audio_start);
                        return try self.typed.registry.makeResult(self.typed.registry.t_audio_stream_running, self.typed.registry.t_string);
                    }
                }

                // @cli Struct::parse()
                if (std.mem.eql(u8, rhs, "parse") and args.len == 0) {
                    if (self.typed.registry.struct_by_name.get(lhs)) |sid| {
                        const sdef = self.typed.registry.structs.items[sid];
                        if (sdef.cli_attr == null) {
                            self.diags.reportError(call_expr.span, "struct '{s}' must be annotated with @cli(...) to call ::parse()", .{lhs});
                        }
                        try self.typed.call_targets.put(call_expr, .{ .builtin_cli_parse = sid });
                        return try self.typed.registry.makeStructType(sid);
                    }
                }

                // Container constructors: Map::new(), Set::new(), SlotMap::new(), Graph::new(), Tree::new(), LinkedList::new(), RingBuffer::new(), Channel::new()
                if (std.mem.eql(u8, rhs, "new")) {
                    if (std.mem.eql(u8, lhs, "Atomic")) {
                        if (args.len != 1) {
                            self.diags.reportError(call_expr.span, "Atomic::new(val) expects 1 argument", .{});
                            return self.typed.registry.t_error;
                        }
                        const inner_exp = if (expected != null and expected.?.* == .atomic_t) expected.?.atomic_t else null;
                        const vty = try self.checkExpr(args[0].expr, inner_exp);
                        const at_ty = try self.typed.registry.makeAtomic(inner_exp orelse vty);
                        try self.typed.call_targets.put(call_expr, .{ .builtin_atomic_new = at_ty });
                        return at_ty;
                    }
                    if (std.mem.eql(u8, lhs, "Map") or
                        std.mem.eql(u8, lhs, "Set") or
                        std.mem.eql(u8, lhs, "SlotMap") or
                        std.mem.eql(u8, lhs, "Graph") or
                        std.mem.eql(u8, lhs, "Tree") or
                        std.mem.eql(u8, lhs, "LinkedList") or
                        std.mem.eql(u8, lhs, "RingBuffer") or
                        std.mem.eql(u8, lhs, "Channel"))
                    {
                        if (args.len != 0) {
                            self.diags.reportError(call_expr.span, "{s}::new() expects 0 arguments", .{lhs});
                        }
                        const container_ty = expected orelse {
                            self.diags.reportError(call_expr.span, "{s}::new() requires a type annotation on the binding", .{lhs});
                            return self.typed.registry.t_error;
                        };
                        try self.typed.call_targets.put(call_expr, .{ .builtin_container_new = container_ty });
                        return container_ty;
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
                    self.checkVisibility(edef.module_id, edef.is_pub, edef.name, callee.span);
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

                // Module-qualified function call: `mod::func(...)`
                if (self.typed.registry.fns.get(rhs)) |fn_def| {
                    const mod_name = self.typed.module_names.get(fn_def.module_id) orelse "";
                    if (std.mem.eql(u8, mod_name, lhs)) {
                        return try self.checkUserFnCall(call_expr, fn_def, args);
                    }
                }
            }
        }

        self.diags.reportError(callee.span, "expression is not callable", .{});
        return self.typed.registry.t_error;
    }

    fn checkUserFnCall(self: *Checker, call_expr: *const ast.Expr, fn_def: types_mod.FnDef, args: []const ast.CallArg) !*const Type {
        self.checkVisibility(fn_def.module_id, fn_def.is_pub, fn_def.name, call_expr.span);
        if (args.len != fn_def.params.len) {
            self.diags.reportError(call_expr.span, "function '{s}' expects {d} argument(s), found {d}", .{ fn_def.name, fn_def.params.len, args.len });
        } else {
            for (args, fn_def.params) |arg, param| {
                const aty = try self.checkExpr(arg.expr, param.ty);
                if (!Type.eql(param.ty, aty)) {
                    const exp_s = try self.typed.registry.formatType(param.ty, self.arena);
                    const got_s = try self.typed.registry.formatType(aty, self.arena);
                    self.diags.reportError(arg.span, "argument type mismatch for parameter '{s}': expected {s}, found {s}", .{ param.name, exp_s, got_s });
                } else if (param.ty.* == .range_int_t) {
                    const has_rc = (arg.expr.attr != null and std.mem.eql(u8, arg.expr.attr.?, "runtime_check"));
                    try self.verifyRangeBound(arg.expr, param.ty.range_int_t.min, param.ty.range_int_t.max, has_rc);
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
                        if (arg.expr.kind == .path and arg.mode != .move) {
                            self.diags.reportError(arg.span, "parameter '{s}' takes ownership; pass variable with 'move'", .{param.name});
                        } else if (arg.mode == .inout) {
                            self.diags.reportError(arg.span, "parameter '{s}' expects 'move', not 'inout'", .{param.name});
                        }
                    },
                }
            }
        }
        try self.typed.call_targets.put(call_expr, .{ .user_fn = fn_def.name });
        return fn_def.return_type;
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
                    if (args.len == 1) {
                        const aty = try self.checkExpr(args[0].expr, elem_ty);
                        if (!Type.eql(elem_ty, aty)) self.diags.reportError(args[0].span, "List.push() element type mismatch", .{});
                    } else self.diags.reportError(call_expr.span, "List.push(item) expects 1 argument", .{});
                    try self.typed.call_targets.put(call_expr, .{ .method = .list_push });
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, method, "len")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .list_len });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "resize")) {
                    self.checkMutableLvalue(receiver, "cannot call '.resize()' on immutable 'let' List");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_i64);
                    try self.typed.call_targets.put(call_expr, .{ .method = .list_resize });
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, method, "clone")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .list_clone });
                    return obj_ty;
                }
                if (std.mem.eql(u8, method, "to_owned")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .list_to_owned });
                    return obj_ty;
                }
            },
            .string_t => {
                if (std.mem.eql(u8, method, "clone")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .string_clone });
                    return self.typed.registry.t_string;
                }
                if (std.mem.eql(u8, method, "to_owned")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .string_to_owned });
                    return self.typed.registry.t_string;
                }
                if (std.mem.eql(u8, method, "len")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .string_len });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "trim")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .string_trim });
                    return self.typed.registry.t_string;
                }
                if (std.mem.eql(u8, method, "as_cstr")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .string_as_cstr });
                    return try self.typed.registry.makeRawPtr(self.typed.registry.t_u8);
                }
            },
            .cmd_t => {
                if (std.mem.eql(u8, method, "pipe")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_cmd);
                    try self.typed.call_targets.put(call_expr, .{ .method = .cmd_pipe });
                    return self.typed.registry.t_cmd;
                }
                if (std.mem.eql(u8, method, "output")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .cmd_output });
                    return try self.typed.registry.makeResult(self.typed.registry.t_cmd_output, self.typed.registry.t_string);
                }
                if (std.mem.eql(u8, method, "spawn")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .cmd_spawn });
                    return try self.typed.registry.makeResult(self.typed.registry.t_process_running, self.typed.registry.t_string);
                }
            },
            .typestate_t => |ts| {
                if (ts.kind == .file and ts.state == .open) {
                    if (std.mem.eql(u8, method, "read_text")) {
                        try self.typed.call_targets.put(call_expr, .{ .method = .file_read_text });
                        return try self.typed.registry.makeResult(self.typed.registry.t_string, self.typed.registry.t_string);
                    }
                    if (std.mem.eql(u8, method, "write_text")) {
                        if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                        try self.typed.call_targets.put(call_expr, .{ .method = .file_write_text });
                        return try self.typed.registry.makeResult(self.typed.registry.t_void, self.typed.registry.t_string);
                    }
                    if (std.mem.eql(u8, method, "close")) {
                        try self.typed.call_targets.put(call_expr, .{ .method = .file_close });
                        return self.typed.registry.t_void;
                    }
                } else if (ts.kind == .process and ts.state == .running) {
                    if (std.mem.eql(u8, method, "wait")) {
                        try self.typed.call_targets.put(call_expr, .{ .method = .process_wait });
                        return try self.typed.registry.makeResult(self.typed.registry.t_i64, self.typed.registry.t_string);
                    }
                } else if (ts.kind == .tcp_stream and ts.state == .connected) {
                    if (std.mem.eql(u8, method, "read")) {
                        try self.typed.call_targets.put(call_expr, .{ .method = .tcp_stream_read });
                        return try self.typed.registry.makeResult(self.typed.registry.t_string, self.typed.registry.t_string);
                    }
                    if (std.mem.eql(u8, method, "write")) {
                        if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                        try self.typed.call_targets.put(call_expr, .{ .method = .tcp_stream_write });
                        return try self.typed.registry.makeResult(self.typed.registry.t_i64, self.typed.registry.t_string);
                    }
                    if (std.mem.eql(u8, method, "close")) {
                        try self.typed.call_targets.put(call_expr, .{ .method = .tcp_stream_close });
                        return self.typed.registry.t_void;
                    }
                } else if (ts.kind == .audio_stream and ts.state == .running) {
                    if (std.mem.eql(u8, method, "frames_processed")) {
                        try self.typed.call_targets.put(call_expr, .{ .method = .audio_frames_processed });
                        return self.typed.registry.t_i64;
                    }
                    if (std.mem.eql(u8, method, "stop")) {
                        try self.typed.call_targets.put(call_expr, .{ .method = .audio_stop });
                        return self.typed.registry.t_void;
                    }
                }
            },
            .tcp_listener_t => {
                if (std.mem.eql(u8, method, "port")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .tcp_listener_port });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "accept")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .tcp_listener_accept });
                    return try self.typed.registry.makeResult(self.typed.registry.t_tcp_stream_connected, self.typed.registry.t_string);
                }
                if (std.mem.eql(u8, method, "close")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .tcp_listener_close });
                    return self.typed.registry.t_void;
                }
            },
            .udp_socket_t => {
                if (std.mem.eql(u8, method, "port")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .udp_port });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "send_to")) {
                    if (args.len == 2) {
                        _ = try self.checkExpr(args[0].expr, self.typed.registry.t_string);
                        _ = try self.checkExpr(args[1].expr, self.typed.registry.t_string);
                    }
                    try self.typed.call_targets.put(call_expr, .{ .method = .udp_send_to });
                    return try self.typed.registry.makeResult(self.typed.registry.t_i64, self.typed.registry.t_string);
                }
                if (std.mem.eql(u8, method, "recv_from")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .udp_recv_from });
                    return try self.typed.registry.makeResult(self.typed.registry.t_string, self.typed.registry.t_string);
                }
                if (std.mem.eql(u8, method, "close")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .udp_close });
                    return self.typed.registry.t_void;
                }
            },
            .map_t => |m| {
                if (std.mem.eql(u8, method, "insert")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable Map");
                    if (args.len == 2) {
                        _ = try self.checkExpr(args[0].expr, m.key);
                        _ = try self.checkExpr(args[1].expr, m.val);
                    }
                    try self.typed.call_targets.put(call_expr, .{ .method = .map_insert });
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, method, "get")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, m.key);
                    try self.typed.call_targets.put(call_expr, .{ .method = .map_get });
                    return try self.typed.registry.makeOption(m.val);
                }
                if (std.mem.eql(u8, method, "contains")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, m.key);
                    try self.typed.call_targets.put(call_expr, .{ .method = .map_contains });
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, method, "remove")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable Map");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, m.key);
                    try self.typed.call_targets.put(call_expr, .{ .method = .map_remove });
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, method, "len")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .map_len });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "clone")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .map_clone });
                    return obj_ty;
                }
            },
            .set_t => |elem| {
                if (std.mem.eql(u8, method, "insert")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable Set");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .set_insert });
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, method, "contains")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .set_contains });
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, method, "remove")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable Set");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .set_remove });
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, method, "len")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .set_len });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "clone")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .set_clone });
                    return obj_ty;
                }
            },
            .slot_map_t => |elem| {
                if (std.mem.eql(u8, method, "insert")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable SlotMap");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .slot_map_insert });
                    return self.typed.registry.t_handle_slot;
                }
                if (std.mem.eql(u8, method, "get")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_slot);
                    try self.typed.call_targets.put(call_expr, .{ .method = .slot_map_get });
                    return try self.typed.registry.makeOption(elem);
                }
                if (std.mem.eql(u8, method, "remove")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable SlotMap");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_slot);
                    try self.typed.call_targets.put(call_expr, .{ .method = .slot_map_remove });
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, method, "len")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .slot_map_len });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "clone")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .slot_map_clone });
                    return obj_ty;
                }
            },
            .graph_t => |g| {
                if (std.mem.eql(u8, method, "add_node")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable Graph");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, g.node);
                    try self.typed.call_targets.put(call_expr, .{ .method = .graph_add_node });
                    return self.typed.registry.t_handle_node;
                }
                if (std.mem.eql(u8, method, "add_edge")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable Graph");
                    if (args.len == 3) {
                        _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_node);
                        _ = try self.checkExpr(args[1].expr, self.typed.registry.t_handle_node);
                        _ = try self.checkExpr(args[2].expr, g.edge);
                    }
                    try self.typed.call_targets.put(call_expr, .{ .method = .graph_add_edge });
                    return self.typed.registry.t_handle_edge;
                }
                if (std.mem.eql(u8, method, "remove_node")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable Graph");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_node);
                    try self.typed.call_targets.put(call_expr, .{ .method = .graph_remove_node });
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, method, "get")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_node);
                    try self.typed.call_targets.put(call_expr, .{ .method = .graph_get });
                    return try self.typed.registry.makeOption(g.node);
                }
                if (std.mem.eql(u8, method, "neighbors")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_node);
                    try self.typed.call_targets.put(call_expr, .{ .method = .graph_neighbors });
                    return try self.typed.registry.makeList(self.typed.registry.t_handle_node);
                }
                if (std.mem.eql(u8, method, "node_count")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .graph_node_count });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "clone")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .graph_clone });
                    return obj_ty;
                }
            },
            .tree_t => |elem| {
                if (std.mem.eql(u8, method, "add_root")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable Tree");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .tree_add_root });
                    return self.typed.registry.t_handle_tree;
                }
                if (std.mem.eql(u8, method, "add_child")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable Tree");
                    if (args.len == 2) {
                        _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_tree);
                        _ = try self.checkExpr(args[1].expr, elem);
                    }
                    try self.typed.call_targets.put(call_expr, .{ .method = .tree_add_child });
                    return self.typed.registry.t_handle_tree;
                }
                if (std.mem.eql(u8, method, "parent")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_tree);
                    try self.typed.call_targets.put(call_expr, .{ .method = .tree_parent });
                    return try self.typed.registry.makeOption(self.typed.registry.t_handle_tree);
                }
                if (std.mem.eql(u8, method, "children")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_tree);
                    try self.typed.call_targets.put(call_expr, .{ .method = .tree_children });
                    return try self.typed.registry.makeList(self.typed.registry.t_handle_tree);
                }
                if (std.mem.eql(u8, method, "get")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_tree);
                    try self.typed.call_targets.put(call_expr, .{ .method = .tree_get });
                    return try self.typed.registry.makeOption(elem);
                }
                if (std.mem.eql(u8, method, "remove")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable Tree");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_tree);
                    try self.typed.call_targets.put(call_expr, .{ .method = .tree_remove });
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, method, "clone")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .tree_clone });
                    return obj_ty;
                }
            },
            .linked_list_t => |elem| {
                if (std.mem.eql(u8, method, "push_back")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable LinkedList");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .linked_list_push_back });
                    return self.typed.registry.t_handle_list;
                }
                if (std.mem.eql(u8, method, "push_front")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable LinkedList");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .linked_list_push_front });
                    return self.typed.registry.t_handle_list;
                }
                if (std.mem.eql(u8, method, "pop_front")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable LinkedList");
                    try self.typed.call_targets.put(call_expr, .{ .method = .linked_list_pop_front });
                    return try self.typed.registry.makeOption(elem);
                }
                if (std.mem.eql(u8, method, "pop_back")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable LinkedList");
                    try self.typed.call_targets.put(call_expr, .{ .method = .linked_list_pop_back });
                    return try self.typed.registry.makeOption(elem);
                }
                if (std.mem.eql(u8, method, "get")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_list);
                    try self.typed.call_targets.put(call_expr, .{ .method = .linked_list_get });
                    return try self.typed.registry.makeOption(elem);
                }
                if (std.mem.eql(u8, method, "remove")) {
                    self.checkMutableLvalue(receiver, "cannot mutate immutable LinkedList");
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, self.typed.registry.t_handle_list);
                    try self.typed.call_targets.put(call_expr, .{ .method = .linked_list_remove });
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, method, "len")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .linked_list_len });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "clone")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .linked_list_clone });
                    return obj_ty;
                }
            },
            .ring_buffer_t => |rb| {
                if (std.mem.eql(u8, method, "push")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, rb.elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .ring_buffer_push });
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, method, "pop")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .ring_buffer_pop });
                    return try self.typed.registry.makeOption(rb.elem);
                }
                if (std.mem.eql(u8, method, "len")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .ring_buffer_len });
                    return self.typed.registry.t_i64;
                }
                if (std.mem.eql(u8, method, "is_empty")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .ring_buffer_is_empty });
                    return self.typed.registry.t_bool;
                }
                if (std.mem.eql(u8, method, "is_full")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .ring_buffer_is_full });
                    return self.typed.registry.t_bool;
                }
            },
            .channel_t => |elem| {
                if (std.mem.eql(u8, method, "send")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .channel_send });
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, method, "recv")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .channel_recv });
                    return try self.typed.registry.makeOption(elem);
                }
                if (std.mem.eql(u8, method, "try_recv")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .channel_try_recv });
                    return try self.typed.registry.makeOption(elem);
                }
                if (std.mem.eql(u8, method, "close")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .channel_close });
                    return self.typed.registry.t_void;
                }
            },
            .atomic_t => |elem| {
                if (std.mem.eql(u8, method, "load")) {
                    try self.typed.call_targets.put(call_expr, .{ .method = .atomic_load });
                    return elem;
                }
                if (std.mem.eql(u8, method, "store")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .atomic_store });
                    return self.typed.registry.t_void;
                }
                if (std.mem.eql(u8, method, "fetch_add")) {
                    if (args.len == 1) _ = try self.checkExpr(args[0].expr, elem);
                    try self.typed.call_targets.put(call_expr, .{ .method = .atomic_fetch_add });
                    return elem;
                }
            },
            .struct_t, .enum_t, .machine_t, .cmd_output_t => {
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
