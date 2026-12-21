const std = @import("std");
const Span = @import("span.zig").Span;
const ast = @import("ast.zig");
const ModuleId = @import("modules.zig").ModuleId;

pub const IntKind = enum {
    i8,
    i16,
    i32,
    i64,
    u8,
    u16,
    u32,
    u64,

    pub fn byteSize(self: IntKind) usize {
        return switch (self) {
            .i8, .u8 => 1,
            .i16, .u16 => 2,
            .i32, .u32 => 4,
            .i64, .u64 => 8,
        };
    }

    pub fn zigName(self: IntKind) []const u8 {
        return @tagName(self);
    }
};

pub const FloatKind = enum {
    f32,
    f64,

    pub fn byteSize(self: FloatKind) usize {
        return switch (self) {
            .f32 => 4,
            .f64 => 8,
        };
    }

    pub fn zigName(self: FloatKind) []const u8 {
        return @tagName(self);
    }
};

pub const ResourceKind = enum {
    file,
    process,
    tcp_stream,
    audio_stream,
};

pub const ResourceState = enum {
    open,
    closed,
    running,
    exited,
    connected,
    stopped,
};

pub const HandleKind = enum {
    slot,
    node,
    edge,
    tree_node,
    list_node,
};

pub const StructId = u32;
pub const EnumId = u32;
pub const MachineId = u32;
pub const VarId = u32;

/// Extensible tagged union for SaintLang types (M1 + M2, ready for M3-M4).
pub const Type = union(enum) {
    void_t,
    never_t,
    bool_t,
    char_t,
    string_t,
    int_t: IntKind,
    range_int_t: struct {
        min: i64,
        max: i64,
    },
    float_t: FloatKind,
    list_t: *const Type,
    option_t: *const Type,
    result_t: struct {
        ok: *const Type,
        err: *const Type,
    },
    struct_t: StructId,
    enum_t: EnumId,
    machine_t: MachineId,
    typestate_t: struct {
        kind: ResourceKind,
        state: ResourceState,
    },
    map_t: struct {
        key: *const Type,
        val: *const Type,
    },
    set_t: *const Type,
    handle_t: HandleKind,
    slot_map_t: *const Type,
    graph_t: struct {
        node: *const Type,
        edge: *const Type,
    },
    tree_t: *const Type,
    linked_list_t: *const Type,
    ring_buffer_t: struct {
        elem: *const Type,
        cap: usize,
    },
    channel_t: *const Type,
    atomic_t: *const Type,
    raw_ptr_t: *const Type,
    tcp_listener_t,
    udp_socket_t,
    file_t,
    cmd_t,
    cmd_output_t,
    error_t,

    pub fn isPrimitive(self: Type) bool {
        return switch (self) {
            .void_t, .never_t, .bool_t, .char_t, .int_t, .range_int_t, .float_t, .handle_t, .raw_ptr_t => true,
            else => false,
        };
    }

    pub fn isNumeric(self: Type) bool {
        return switch (self) {
            .int_t, .range_int_t, .float_t => true,
            else => false,
        };
    }

    pub fn isInt(self: Type) bool {
        return self == .int_t or self == .range_int_t;
    }

    pub fn eql(a: *const Type, b: *const Type) bool {
        if (a == b) return true;
        if (a.* == .error_t or b.* == .error_t) return true;
        if (a.* == .never_t or b.* == .never_t) return true;
        // Range-bounded int is compatible with i64 / int (bounds checked separately in checker).
        if ((a.* == .range_int_t and b.* == .int_t and b.int_t == .i64) or
            (b.* == .range_int_t and a.* == .int_t and a.int_t == .i64))
        {
            return true;
        }
        if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
        return switch (a.*) {
            .void_t, .never_t, .bool_t, .char_t, .string_t, .file_t, .cmd_t, .cmd_output_t, .error_t => true,
            .int_t => |k| k == b.int_t,
            .range_int_t => |r| r.min == b.range_int_t.min and r.max == b.range_int_t.max,
            .float_t => |k| k == b.float_t,
            .list_t => |inner| eql(inner, b.list_t),
            .option_t => |inner| eql(inner, b.option_t),
            .result_t => |r| eql(r.ok, b.result_t.ok) and eql(r.err, b.result_t.err),
            .struct_t => |id| id == b.struct_t,
            .enum_t => |id| id == b.enum_t,
            .machine_t => |id| id == b.machine_t,
            .typestate_t => |ts| ts.kind == b.typestate_t.kind and ts.state == b.typestate_t.state,
            .map_t => |m| eql(m.key, b.map_t.key) and eql(m.val, b.map_t.val),
            .set_t => |s| eql(s, b.set_t),
            .handle_t => |h| h == b.handle_t,
            .slot_map_t => |s| eql(s, b.slot_map_t),
            .graph_t => |g| eql(g.node, b.graph_t.node) and eql(g.edge, b.graph_t.edge),
            .tree_t => |t| eql(t, b.tree_t),
            .linked_list_t => |l| eql(l, b.linked_list_t),
            .ring_buffer_t => |rb| eql(rb.elem, b.ring_buffer_t.elem) and rb.cap == b.ring_buffer_t.cap,
            .channel_t => |c| eql(c, b.channel_t),
            .atomic_t => |at| eql(at, b.atomic_t),
            .raw_ptr_t => |p| eql(p, b.raw_ptr_t),
            .tcp_listener_t, .udp_socket_t => true,
        };
    }
};

pub const StructFieldDef = struct {
    name: []const u8,
    ty: *const Type,
    default_expr: ?*ast.Expr,
    arg_attr: ?ast.Attribute = null,
    span: Span,
};

pub const StructDef = struct {
    id: StructId,
    module_id: ModuleId = 0,
    is_pub: bool = true,
    cli_attr: ?ast.Attribute = null,
    name: []const u8,
    fields: []const StructFieldDef,
    span: Span,
};

pub const EnumVariantDef = struct {
    name: []const u8,
    is_default: bool,
    payload_types: []const *const Type,
    payload_field_names: []const []const u8 = &.{},
    span: Span,
};

pub const EnumDef = struct {
    id: EnumId,
    module_id: ModuleId = 0,
    is_pub: bool = true,
    name: []const u8,
    variants: []const EnumVariantDef,
    default_variant: ?usize,
    span: Span,
};

pub const TransitionPair = struct {
    from_idx: usize,
    to_idx: usize,
    span: Span,
};

pub const MachineDef = struct {
    id: MachineId,
    module_id: ModuleId = 0,
    is_pub: bool = true,
    name: []const u8,
    states: []const EnumVariantDef,
    transitions: []const TransitionPair,
    span: Span,

    pub fn findState(self: *const MachineDef, state_name: []const u8) ?usize {
        for (self.states, 0..) |st, idx| {
            if (std.mem.eql(u8, st.name, state_name)) return idx;
        }
        return null;
    }

    pub fn isTransitionAllowed(self: *const MachineDef, from_idx: usize, to_idx: usize) bool {
        for (self.transitions) |tr| {
            if (tr.from_idx == from_idx and tr.to_idx == to_idx) return true;
        }
        return false;
    }
};

pub const FnParamDef = struct {
    mode: ast.ParamMode,
    name: []const u8,
    ty: *const Type,
    span: Span,
};

pub const FnDef = struct {
    module_id: ModuleId = 0,
    is_pub: bool = true,
    is_export_c: bool = false,
    is_test: bool = false,
    name: []const u8,
    params: []const FnParamDef,
    return_type: *const Type,
    span: Span,
    decl: *const ast.FnDecl,
};

pub const ExternFnDef = struct {
    module_id: ModuleId = 0,
    abi: []const u8,
    library: ?[]const u8,
    name: []const u8,
    params: []const FnParamDef,
    return_type: *const Type,
    span: Span,
};

pub const TypeRegistry = struct {
    arena: std.mem.Allocator,
    structs: std.ArrayList(StructDef) = .empty,
    struct_by_name: std.StringHashMap(StructId),
    enums: std.ArrayList(EnumDef) = .empty,
    enum_by_name: std.StringHashMap(EnumId),
    machines: std.ArrayList(MachineDef) = .empty,
    machine_by_name: std.StringHashMap(MachineId),
    fns: std.StringHashMap(FnDef),
    extern_fns: std.StringHashMap(ExternFnDef),

    // Cached singleton primitive types
    t_void: *const Type,
    t_never: *const Type,
    t_bool: *const Type,
    t_char: *const Type,
    t_string: *const Type,
    t_i8: *const Type,
    t_i16: *const Type,
    t_i32: *const Type,
    t_i64: *const Type,
    t_u8: *const Type,
    t_u16: *const Type,
    t_u32: *const Type,
    t_u64: *const Type,
    t_f32: *const Type,
    t_f64: *const Type,
    t_file: *const Type,
    t_file_open: *const Type,
    t_process_running: *const Type,
    t_tcp_listener: *const Type,
    t_tcp_stream_connected: *const Type,
    t_udp_socket: *const Type,
    t_audio_stream_running: *const Type,
    t_cmd: *const Type,
    t_cmd_output: *const Type,
    t_handle_slot: *const Type,
    t_handle_node: *const Type,
    t_handle_edge: *const Type,
    t_handle_tree: *const Type,
    t_handle_list: *const Type,
    t_error: *const Type,

    pub fn init(arena: std.mem.Allocator) !TypeRegistry {
        return .{
            .arena = arena,
            .struct_by_name = std.StringHashMap(StructId).init(arena),
            .enum_by_name = std.StringHashMap(EnumId).init(arena),
            .machine_by_name = std.StringHashMap(MachineId).init(arena),
            .fns = std.StringHashMap(FnDef).init(arena),
            .extern_fns = std.StringHashMap(ExternFnDef).init(arena),
            .t_void = try allocType(arena, .void_t),
            .t_never = try allocType(arena, .never_t),
            .t_bool = try allocType(arena, .bool_t),
            .t_char = try allocType(arena, .char_t),
            .t_string = try allocType(arena, .string_t),
            .t_i8 = try allocType(arena, .{ .int_t = .i8 }),
            .t_i16 = try allocType(arena, .{ .int_t = .i16 }),
            .t_i32 = try allocType(arena, .{ .int_t = .i32 }),
            .t_i64 = try allocType(arena, .{ .int_t = .i64 }),
            .t_u8 = try allocType(arena, .{ .int_t = .u8 }),
            .t_u16 = try allocType(arena, .{ .int_t = .u16 }),
            .t_u32 = try allocType(arena, .{ .int_t = .u32 }),
            .t_u64 = try allocType(arena, .{ .int_t = .u64 }),
            .t_f32 = try allocType(arena, .{ .float_t = .f32 }),
            .t_f64 = try allocType(arena, .{ .float_t = .f64 }),
            .t_file = try allocType(arena, .file_t),
            .t_file_open = try allocType(arena, .{ .typestate_t = .{ .kind = .file, .state = .open } }),
            .t_process_running = try allocType(arena, .{ .typestate_t = .{ .kind = .process, .state = .running } }),
            .t_tcp_listener = try allocType(arena, .tcp_listener_t),
            .t_tcp_stream_connected = try allocType(arena, .{ .typestate_t = .{ .kind = .tcp_stream, .state = .connected } }),
            .t_udp_socket = try allocType(arena, .udp_socket_t),
            .t_audio_stream_running = try allocType(arena, .{ .typestate_t = .{ .kind = .audio_stream, .state = .running } }),
            .t_cmd = try allocType(arena, .cmd_t),
            .t_cmd_output = try allocType(arena, .cmd_output_t),
            .t_handle_slot = try allocType(arena, .{ .handle_t = .slot }),
            .t_handle_node = try allocType(arena, .{ .handle_t = .node }),
            .t_handle_edge = try allocType(arena, .{ .handle_t = .edge }),
            .t_handle_tree = try allocType(arena, .{ .handle_t = .tree_node }),
            .t_handle_list = try allocType(arena, .{ .handle_t = .list_node }),
            .t_error = try allocType(arena, .error_t),
        };
    }

    pub fn allocType(arena: std.mem.Allocator, val: Type) !*const Type {
        const ptr = try arena.create(Type);
        ptr.* = val;
        return ptr;
    }

    pub fn makeRangeInt(self: *TypeRegistry, min: i64, max: i64) !*const Type {
        return allocType(self.arena, .{ .range_int_t = .{ .min = min, .max = max } });
    }

    pub fn makeList(self: *TypeRegistry, elem: *const Type) !*const Type {
        return allocType(self.arena, .{ .list_t = elem });
    }

    pub fn makeOption(self: *TypeRegistry, inner: *const Type) !*const Type {
        return allocType(self.arena, .{ .option_t = inner });
    }

    pub fn makeResult(self: *TypeRegistry, ok: *const Type, err: *const Type) !*const Type {
        return allocType(self.arena, .{ .result_t = .{ .ok = ok, .err = err } });
    }

    pub fn makeStructType(self: *TypeRegistry, id: StructId) !*const Type {
        return allocType(self.arena, .{ .struct_t = id });
    }

    pub fn makeEnumType(self: *TypeRegistry, id: EnumId) !*const Type {
        return allocType(self.arena, .{ .enum_t = id });
    }

    pub fn makeMachineType(self: *TypeRegistry, id: MachineId) !*const Type {
        return allocType(self.arena, .{ .machine_t = id });
    }

    pub fn makeMap(self: *TypeRegistry, key: *const Type, val: *const Type) !*const Type {
        return allocType(self.arena, .{ .map_t = .{ .key = key, .val = val } });
    }

    pub fn makeSet(self: *TypeRegistry, elem: *const Type) !*const Type {
        return allocType(self.arena, .{ .set_t = elem });
    }

    pub fn makeSlotMap(self: *TypeRegistry, elem: *const Type) !*const Type {
        return allocType(self.arena, .{ .slot_map_t = elem });
    }

    pub fn makeGraph(self: *TypeRegistry, node: *const Type, edge: *const Type) !*const Type {
        return allocType(self.arena, .{ .graph_t = .{ .node = node, .edge = edge } });
    }

    pub fn makeTree(self: *TypeRegistry, elem: *const Type) !*const Type {
        return allocType(self.arena, .{ .tree_t = elem });
    }

    pub fn makeLinkedList(self: *TypeRegistry, elem: *const Type) !*const Type {
        return allocType(self.arena, .{ .linked_list_t = elem });
    }

    pub fn makeRingBuffer(self: *TypeRegistry, elem: *const Type, cap: usize) !*const Type {
        return allocType(self.arena, .{ .ring_buffer_t = .{ .elem = elem, .cap = cap } });
    }

    pub fn makeChannel(self: *TypeRegistry, elem: *const Type) !*const Type {
        return allocType(self.arena, .{ .channel_t = elem });
    }

    pub fn makeAtomic(self: *TypeRegistry, elem: *const Type) !*const Type {
        return allocType(self.arena, .{ .atomic_t = elem });
    }

    pub fn makeRawPtr(self: *TypeRegistry, elem: *const Type) !*const Type {
        return allocType(self.arena, .{ .raw_ptr_t = elem });
    }

    /// Returns true if a type owns heap memory / OS resources and therefore moves by default.
    pub fn isHeapBacked(self: *const TypeRegistry, ty: *const Type) bool {
        return switch (ty.*) {
            .string_t,
            .list_t,
            .file_t,
            .cmd_t,
            .cmd_output_t,
            .typestate_t,
            .map_t,
            .set_t,
            .slot_map_t,
            .graph_t,
            .tree_t,
            .linked_list_t,
            .channel_t,
            .tcp_listener_t,
            .udp_socket_t,
            => true,
            .option_t => |inner| self.isHeapBacked(inner),
            .result_t => |r| self.isHeapBacked(r.ok) or self.isHeapBacked(r.err),
            .struct_t => |id| {
                const s = self.structs.items[id];
                for (s.fields) |f| {
                    if (self.isHeapBacked(f.ty)) return true;
                }
                return false;
            },
            .enum_t => |id| {
                const e = self.enums.items[id];
                for (e.variants) |v| {
                    for (v.payload_types) |pt| {
                        if (self.isHeapBacked(pt)) return true;
                    }
                }
                return false;
            },
            .machine_t => |id| {
                const m = self.machines.items[id];
                for (m.states) |st| {
                    for (st.payload_types) |pt| {
                        if (self.isHeapBacked(pt)) return true;
                    }
                }
                return false;
            },
            else => false,
        };
    }

    /// Returns true if the type supports recursive default construction (`Type::default()`).
    pub fn hasDefault(self: *const TypeRegistry, ty: *const Type) bool {
        return switch (ty.*) {
            .void_t,
            .bool_t,
            .char_t,
            .string_t,
            .int_t,
            .float_t,
            .list_t,
            .option_t,
            .map_t,
            .set_t,
            .slot_map_t,
            .graph_t,
            .tree_t,
            .linked_list_t,
            .ring_buffer_t,
            .channel_t,
            .atomic_t,
            => true,
            .range_int_t => |r| r.min <= 0 and 0 <= r.max,
            .struct_t => |id| {
                const s = self.structs.items[id];
                for (s.fields) |f| {
                    if (f.default_expr == null and !self.hasDefault(f.ty)) return false;
                }
                return true;
            },
            .enum_t => |id| {
                const e = self.enums.items[id];
                if (e.default_variant) |dv| {
                    for (e.variants[dv].payload_types) |pt| {
                        if (!self.hasDefault(pt)) return false;
                    }
                    return true;
                }
                return false;
            },
            else => false,
        };
    }

    pub fn formatType(self: *const TypeRegistry, ty: *const Type, allocator: std.mem.Allocator) ![]const u8 {
        return switch (ty.*) {
            .void_t => "void",
            .never_t => "never",
            .bool_t => "bool",
            .char_t => "char",
            .string_t => "string",
            .int_t => |k| if (k == .i64) "int" else k.zigName(),
            .range_int_t => |r| std.fmt.allocPrint(allocator, "int<{d}..{d}>", .{ r.min, r.max }),
            .float_t => |k| k.zigName(),
            .file_t => "File",
            .cmd_t => "Cmd",
            .cmd_output_t => "CmdOutput",
            .error_t => "<error>",
            .typestate_t => |ts| switch (ts.kind) {
                .file => if (ts.state == .open) "File<Open>" else "File<Closed>",
                .process => if (ts.state == .running) "Process<Running>" else "Process<Exited>",
                .tcp_stream => if (ts.state == .connected) "TcpStream<Connected>" else "TcpStream<Closed>",
                .audio_stream => if (ts.state == .running) "AudioStream<Running>" else "AudioStream<Stopped>",
            },
            .tcp_listener_t => "TcpListener",
            .udp_socket_t => "UdpSocket",
            .raw_ptr_t => |p| std.fmt.allocPrint(allocator, "raw_ptr<{s}>", .{try self.formatType(p, allocator)}),
            .handle_t => |h| switch (h) {
                .slot => "Handle",
                .node => "NodeId",
                .edge => "EdgeId",
                .tree_node => "TreeNode",
                .list_node => "ListNode",
            },
            .list_t => |inner| std.fmt.allocPrint(allocator, "List<{s}>", .{try self.formatType(inner, allocator)}),
            .option_t => |inner| std.fmt.allocPrint(allocator, "Option<{s}>", .{try self.formatType(inner, allocator)}),
            .result_t => |r| std.fmt.allocPrint(allocator, "Result<{s}, {s}>", .{
                try self.formatType(r.ok, allocator),
                try self.formatType(r.err, allocator),
            }),
            .map_t => |m| std.fmt.allocPrint(allocator, "Map<{s}, {s}>", .{
                try self.formatType(m.key, allocator),
                try self.formatType(m.val, allocator),
            }),
            .set_t => |s| std.fmt.allocPrint(allocator, "Set<{s}>", .{try self.formatType(s, allocator)}),
            .slot_map_t => |s| std.fmt.allocPrint(allocator, "SlotMap<{s}>", .{try self.formatType(s, allocator)}),
            .graph_t => |g| std.fmt.allocPrint(allocator, "Graph<{s}, {s}>", .{
                try self.formatType(g.node, allocator),
                try self.formatType(g.edge, allocator),
            }),
            .tree_t => |t| std.fmt.allocPrint(allocator, "Tree<{s}>", .{try self.formatType(t, allocator)}),
            .linked_list_t => |l| std.fmt.allocPrint(allocator, "LinkedList<{s}>", .{try self.formatType(l, allocator)}),
            .ring_buffer_t => |rb| std.fmt.allocPrint(allocator, "RingBuffer<{s}, {d}>", .{
                try self.formatType(rb.elem, allocator),
                rb.cap,
            }),
            .channel_t => |c| std.fmt.allocPrint(allocator, "Channel<{s}>", .{try self.formatType(c, allocator)}),
            .atomic_t => |at| std.fmt.allocPrint(allocator, "Atomic<{s}>", .{try self.formatType(at, allocator)}),
            .struct_t => |id| self.structs.items[id].name,
            .enum_t => |id| self.enums.items[id].name,
            .machine_t => |id| self.machines.items[id].name,
        };
    }
};

pub const VarInfo = struct {
    id: VarId,
    name: []const u8,
    ty: *const Type,
    is_mut: bool,
    param_mode: ?ast.ParamMode = null,
    is_loop_inout: bool = false,
    is_bg_bound: bool = false,
    decl_span: Span,
};

pub const SymbolTable = struct {
    allocator: std.mem.Allocator,
    scopes: std.ArrayList(std.StringHashMap(VarInfo)) = .empty,
    next_var_id: VarId = 1,

    pub fn init(allocator: std.mem.Allocator) SymbolTable {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SymbolTable) void {
        for (self.scopes.items) |*s| s.deinit();
        self.scopes.deinit(self.allocator);
    }

    pub fn pushScope(self: *SymbolTable) !void {
        try self.scopes.append(self.allocator, std.StringHashMap(VarInfo).init(self.allocator));
    }

    pub fn popScope(self: *SymbolTable) void {
        if (self.scopes.items.len > 0) {
            var top = self.scopes.pop().?;
            top.deinit();
        }
    }

    pub fn define(
        self: *SymbolTable,
        name: []const u8,
        ty: *const Type,
        is_mut: bool,
        param_mode: ?ast.ParamMode,
        is_loop_inout: bool,
        span: Span,
    ) !VarInfo {
        const id = self.next_var_id;
        self.next_var_id += 1;
        const info = VarInfo{
            .id = id,
            .name = name,
            .ty = ty,
            .is_mut = is_mut,
            .param_mode = param_mode,
            .is_loop_inout = is_loop_inout,
            .decl_span = span,
        };
        const top = &self.scopes.items[self.scopes.items.len - 1];
        try top.put(name, info);
        return info;
    }

    pub fn lookup(self: *const SymbolTable, name: []const u8) ?VarInfo {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(name)) |info| {
                return info;
            }
        }
        return null;
    }
};
