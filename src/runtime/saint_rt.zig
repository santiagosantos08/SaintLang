const std = @import("std");
const builtin = @import("builtin");

pub var rt_io: std.Io = undefined;
pub var rt_args: []const [:0]const u8 = &.{};
var rt_args_owned: ?[]const [:0]const u8 = null;
var rt_args_arena: ?std.heap.ArenaAllocator = null;
var debug_alloc: std.heap.DebugAllocator(.{}) = .init;

pub fn initRuntime(io: std.Io) void {
    rt_io = io;
}

pub fn initRuntimeWithArgs(init: std.process.Init) void {
    rt_io = init.io;
    rt_args_arena = std.heap.ArenaAllocator.init(allocator());
    const a = rt_args_arena.?.allocator();
    rt_args = init.minimal.args.toSlice(a) catch &.{};
    rt_args_owned = rt_args;
}

pub fn deinitRuntime() void {
    deinitScratchArena();
    if (rt_args_arena) |*ar| {
        ar.deinit();
        rt_args_arena = null;
        rt_args = &.{};
        rt_args_owned = null;
    }
    if (builtin.mode == .Debug) {
        if (debug_alloc.deinit() == .leak) {
            @panic("SaintLang runtime detected a memory leak!");
        }
    }
}

pub fn allocator() std.mem.Allocator {
    if (builtin.mode == .Debug) {
        return debug_alloc.allocator();
    }
    return if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
}

pub fn deinitAny(comptime T: type, ptr: *T) void {
    switch (@typeInfo(T)) {
        .@"struct", .@"union" => {
            if (@hasDecl(T, "deinit")) {
                ptr.deinit();
            }
        },
        else => {},
    }
}

pub fn cloneAny(comptime T: type, val: T) T {
    switch (@typeInfo(T)) {
        .@"struct", .@"union" => {
            if (@hasDecl(T, "clone")) {
                return val.clone();
            }
        },
        else => {},
    }
    return val;
}

pub fn defaultAny(comptime T: type) T {
    return switch (@typeInfo(T)) {
        .void => {},
        .bool => false,
        .int => 0,
        .float => 0.0,
        .@"struct", .@"union" => if (@hasDecl(T, "default")) T.default() else std.mem.zeroes(T),
        else => std.mem.zeroes(T),
    };
}

// =============================================================================
// Frame Scratch Arena (Per-thread O(1) bump-pointer arena, reset at `sync`)
// =============================================================================

const SCRATCH_CAP: usize = 64 * 1024;
threadlocal var scratch_buf: ?[]u8 = null;
threadlocal var scratch_off: usize = 0;

pub fn scratchAlloc(n: usize) []u8 {
    if (scratch_buf == null) {
        scratch_buf = allocator().alloc(u8, SCRATCH_CAP) catch @panic("SaintLang scratch OOM");
        scratch_off = 0;
    }
    const buf = scratch_buf.?;
    if (scratch_off + n > buf.len) {
        // Fallback: reset offset if overflowed in a huge single frame, or panic if > cap
        if (n > buf.len) @panic("SaintLang scratch allocation exceeds 64KiB");
        scratch_off = 0;
    }
    const start = scratch_off;
    scratch_off += n;
    return buf[start .. start + n];
}

pub fn resetScratchArena() void {
    scratch_off = 0;
}

pub fn deinitScratchArena() void {
    if (scratch_buf) |buf| {
        allocator().free(buf);
        scratch_buf = null;
        scratch_off = 0;
    }
}

// =============================================================================
// Core Types: SaintString, SaintList, SaintOption, SaintResult
// =============================================================================

pub const SaintString = struct {
    data: []const u8,
    owned: bool,

    pub fn fromLiteral(s: []const u8) SaintString {
        return .{ .data = s, .owned = false };
    }

    pub fn fromOwned(s: []u8) SaintString {
        return .{ .data = s, .owned = true };
    }

    pub fn fromScratch(s: []const u8) SaintString {
        const dst = scratchAlloc(s.len);
        @memcpy(dst, s);
        return .{ .data = dst, .owned = false };
    }

    pub fn default() SaintString {
        return fromLiteral("");
    }

    pub fn clone(self: SaintString) SaintString {
        const copy = allocator().dupe(u8, self.data) catch @panic("SaintLang OOM");
        return fromOwned(copy);
    }

    pub fn to_owned(self: SaintString) SaintString {
        return self.clone();
    }

    pub fn deinit(self: *SaintString) void {
        if (self.owned) {
            allocator().free(self.data);
            self.owned = false;
        }
    }

    pub fn len(self: SaintString) i64 {
        return @intCast(self.data.len);
    }

    pub fn trim(self: SaintString) SaintString {
        const trimmed = std.mem.trim(u8, self.data, " \t\r\n");
        const copy = allocator().dupe(u8, trimmed) catch @panic("SaintLang OOM");
        return fromOwned(copy);
    }

    pub fn trimScratch(self: SaintString) SaintString {
        const trimmed = std.mem.trim(u8, self.data, " \t\r\n");
        return fromScratch(trimmed);
    }

    pub fn concat(a: SaintString, b: SaintString) SaintString {
        const joined = std.mem.concat(allocator(), u8, &.{ a.data, b.data }) catch @panic("SaintLang OOM");
        return fromOwned(joined);
    }

    pub fn concatScratch(a: SaintString, b: SaintString) SaintString {
        const dst = scratchAlloc(a.data.len + b.data.len);
        @memcpy(dst[0..a.data.len], a.data);
        @memcpy(dst[a.data.len..], b.data);
        return .{ .data = dst, .owned = false };
    }

    pub fn eql(a: SaintString, b: SaintString) bool {
        return std.mem.eql(u8, a.data, b.data);
    }

    pub fn as_cstr(self: SaintString) [*c]u8 {
        return @ptrCast(@constCast(self.data.ptr));
    }
};

pub fn SaintList(comptime T: type) type {
    return struct {
        const Self = @This();
        items_list: std.ArrayList(T) = .empty,

        pub fn init() Self {
            return .{};
        }

        pub fn default() Self {
            return .{};
        }

        pub fn push(self: *Self, item: T) void {
            self.items_list.append(allocator(), item) catch @panic("SaintLang OOM");
        }

        pub fn len(self: *const Self) i64 {
            return @intCast(self.items_list.items.len);
        }

        pub fn resize(self: *Self, new_len_i: i64) void {
            const new_len: usize = if (new_len_i < 0) 0 else @intCast(new_len_i);
            const old_len = self.items_list.items.len;
            if (new_len < old_len) {
                for (self.items_list.items[new_len..old_len]) |*elem| {
                    deinitAny(T, elem);
                }
                self.items_list.shrinkRetainingCapacity(new_len);
            } else if (new_len > old_len) {
                self.items_list.ensureTotalCapacity(allocator(), new_len) catch @panic("SaintLang OOM");
                var i = old_len;
                while (i < new_len) : (i += 1) {
                    self.items_list.appendAssumeCapacity(defaultAny(T));
                }
            }
        }

        pub fn clone(self: *const Self) Self {
            var copy = Self.init();
            copy.items_list.ensureTotalCapacity(allocator(), self.items_list.items.len) catch @panic("SaintLang OOM");
            for (self.items_list.items) |elem| {
                copy.items_list.appendAssumeCapacity(cloneAny(T, elem));
            }
            return copy;
        }

        pub fn to_owned(self: *const Self) Self {
            return self.clone();
        }

        pub fn deinit(self: *Self) void {
            for (self.items_list.items) |*elem| {
                deinitAny(T, elem);
            }
            self.items_list.deinit(allocator());
        }

        pub fn slice(self: *Self) []T {
            return self.items_list.items;
        }

        pub fn constSlice(self: *const Self) []const T {
            return self.items_list.items;
        }

        pub fn at(self: *const Self, idx: i64) T {
            return self.items_list.items[@intCast(idx)];
        }

        pub fn atPtr(self: *Self, idx: i64) *T {
            return &self.items_list.items[@intCast(idx)];
        }
    };
}

pub fn SaintOption(comptime T: type) type {
    return union(enum) {
        const Self = @This();
        some: T,
        none: void,

        pub fn default() Self {
            return .none;
        }

        pub fn clone(self: Self) Self {
            return switch (self) {
                .some => |v| .{ .some = cloneAny(T, v) },
                .none => .none,
            };
        }

        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .some => |*v| deinitAny(T, v),
                .none => {},
            }
        }
    };
}

pub fn SaintResult(comptime T: type, comptime E: type) type {
    return union(enum) {
        const Self = @This();
        ok: T,
        err: E,

        pub fn clone(self: Self) Self {
            return switch (self) {
                .ok => |v| .{ .ok = cloneAny(T, v) },
                .err => |e| .{ .err = cloneAny(E, e) },
            };
        }

        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .ok => |*v| deinitAny(T, v),
                .err => |*e| deinitAny(E, e),
            }
        }
    };
}

// =============================================================================
// M2 Standard Library Data Structures (Map, Set, SlotMap, Graph, Tree, LinkedList)
// =============================================================================

pub fn SaintMap(comptime K: type, comptime V: type) type {
    const is_str = (K == SaintString);
    const Inner = if (is_str) std.StringHashMapUnmanaged(V) else std.AutoHashMapUnmanaged(K, V);
    return struct {
        const Self = @This();
        map: Inner = .empty,

        pub fn init() Self {
            return .{};
        }
        pub fn default() Self {
            return .{};
        }

        pub fn insert(self: *Self, key: K, val: V) void {
            const alloc = allocator();
            if (is_str) {
                const gop = self.map.getOrPut(alloc, key.data) catch @panic("SaintLang OOM");
                if (gop.found_existing) {
                    var old_v = gop.value_ptr.*;
                    deinitAny(V, &old_v);
                    gop.value_ptr.* = val;
                    var k_tmp = key;
                    k_tmp.deinit();
                } else {
                    const duped = alloc.dupe(u8, key.data) catch @panic("SaintLang OOM");
                    gop.key_ptr.* = duped;
                    gop.value_ptr.* = val;
                    var k_tmp = key;
                    k_tmp.deinit();
                }
            } else {
                const gop = self.map.getOrPut(alloc, key) catch @panic("SaintLang OOM");
                if (gop.found_existing) {
                    var old_v = gop.value_ptr.*;
                    deinitAny(V, &old_v);
                }
                gop.value_ptr.* = val;
            }
        }

        pub fn get(self: *const Self, key: K) SaintOption(V) {
            const lookup_k = if (is_str) key.data else key;
            if (self.map.get(lookup_k)) |v| {
                return .{ .some = cloneAny(V, v) };
            }
            return .none;
        }

        pub fn contains(self: *const Self, key: K) bool {
            const lookup_k = if (is_str) key.data else key;
            return self.map.contains(lookup_k);
        }

        pub fn remove(self: *Self, key: K) bool {
            const alloc = allocator();
            const lookup_k = if (is_str) key.data else key;
            if (self.map.fetchRemove(lookup_k)) |kv| {
                if (is_str) alloc.free(kv.key);
                var v = kv.value;
                deinitAny(V, &v);
                return true;
            }
            return false;
        }

        pub fn len(self: *const Self) i64 {
            return @intCast(self.map.count());
        }

        pub fn clone(self: *const Self) Self {
            var copy = Self.init();
            var it = self.map.iterator();
            while (it.next()) |entry| {
                if (is_str) {
                    copy.insert(SaintString.fromLiteral(entry.key_ptr.*), cloneAny(V, entry.value_ptr.*));
                } else {
                    copy.insert(entry.key_ptr.*, cloneAny(V, entry.value_ptr.*));
                }
            }
            return copy;
        }

        pub fn deinit(self: *Self) void {
            const alloc = allocator();
            var it = self.map.iterator();
            while (it.next()) |entry| {
                if (is_str) alloc.free(entry.key_ptr.*);
                deinitAny(V, entry.value_ptr);
            }
            self.map.deinit(alloc);
        }
    };
}

pub fn SaintSet(comptime T: type) type {
    return struct {
        const Self = @This();
        inner: SaintMap(T, void) = .{},

        pub fn init() Self {
            return .{};
        }
        pub fn default() Self {
            return .{};
        }
        pub fn insert(self: *Self, val: T) void {
            self.inner.insert(val, {});
        }
        pub fn contains(self: *const Self, val: T) bool {
            return self.inner.contains(val);
        }
        pub fn remove(self: *Self, val: T) bool {
            return self.inner.remove(val);
        }
        pub fn len(self: *const Self) i64 {
            return self.inner.len();
        }
        pub fn clone(self: *const Self) Self {
            return .{ .inner = self.inner.clone() };
        }
        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }
    };
}

/// 64-bit generational handle `(index: u32, gen: u32)` for SlotMap, Graph, Tree, LinkedList.
pub const SaintHandle = extern struct {
    index: u32 = 0,
    gen: u32 = 0,

    pub fn eql(a: SaintHandle, b: SaintHandle) bool {
        return a.index == b.index and a.gen == b.gen;
    }
};

pub fn SaintSlotMap(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Slot = struct {
            gen: u32,
            occupied: bool,
            value: T,
        };

        slots: std.ArrayList(Slot) = .empty,
        free_list: std.ArrayList(u32) = .empty,
        count: usize = 0,

        pub fn init() Self {
            return .{};
        }
        pub fn default() Self {
            return .{};
        }

        pub fn insert(self: *Self, val: T) SaintHandle {
            const alloc = allocator();
            if (self.free_list.items.len > 0) {
                const idx = self.free_list.pop().?;
                var slot = &self.slots.items[idx];
                slot.occupied = true;
                slot.value = val;
                self.count += 1;
                return .{ .index = idx, .gen = slot.gen };
            }
            const idx: u32 = @intCast(self.slots.items.len);
            self.slots.append(alloc, .{ .gen = 1, .occupied = true, .value = val }) catch @panic("SaintLang OOM");
            self.count += 1;
            return .{ .index = idx, .gen = 1 };
        }

        pub fn get(self: *const Self, h: SaintHandle) SaintOption(T) {
            if (h.index >= self.slots.items.len) return .none;
            const slot = &self.slots.items[h.index];
            if (!slot.occupied or slot.gen != h.gen) return .none;
            return .{ .some = cloneAny(T, slot.value) };
        }

        pub fn getPtr(self: *Self, h: SaintHandle) ?*T {
            if (h.index >= self.slots.items.len) return null;
            const slot = &self.slots.items[h.index];
            if (!slot.occupied or slot.gen != h.gen) return null;
            return &slot.value;
        }

        pub fn getConstPtr(self: *const Self, h: SaintHandle) ?*const T {
            if (h.index >= self.slots.items.len) return null;
            const slot = &self.slots.items[h.index];
            if (!slot.occupied or slot.gen != h.gen) return null;
            return &slot.value;
        }

        pub fn remove(self: *Self, h: SaintHandle) bool {
            if (h.index >= self.slots.items.len) return false;
            var slot = &self.slots.items[h.index];
            if (!slot.occupied or slot.gen != h.gen) return false;
            deinitAny(T, &slot.value);
            slot.occupied = false;
            slot.gen +%= 1;
            if (slot.gen == 0) slot.gen = 1;
            self.free_list.append(allocator(), h.index) catch @panic("SaintLang OOM");
            self.count -= 1;
            return true;
        }

        pub fn len(self: *const Self) i64 {
            return @intCast(self.count);
        }

        pub fn clone(self: *const Self) Self {
            const alloc = allocator();
            var copy = Self.init();
            copy.slots.ensureTotalCapacity(alloc, self.slots.items.len) catch @panic("SaintLang OOM");
            for (self.slots.items) |slot| {
                copy.slots.appendAssumeCapacity(.{
                    .gen = slot.gen,
                    .occupied = slot.occupied,
                    .value = if (slot.occupied) cloneAny(T, slot.value) else undefined,
                });
            }
            copy.free_list.appendSlice(alloc, self.free_list.items) catch @panic("SaintLang OOM");
            copy.count = self.count;
            return copy;
        }

        pub fn deinit(self: *Self) void {
            for (self.slots.items) |*slot| {
                if (slot.occupied) deinitAny(T, &slot.value);
            }
            self.slots.deinit(allocator());
            self.free_list.deinit(allocator());
        }
    };
}

pub fn SaintGraph(comptime N: type, comptime E: type) type {
    return struct {
        const Self = @This();
        const Edge = struct {
            from: SaintHandle,
            to: SaintHandle,
            weight: E,

            pub fn clone(self: Edge) Edge {
                return .{ .from = self.from, .to = self.to, .weight = cloneAny(E, self.weight) };
            }
            pub fn deinit(self: *Edge) void {
                deinitAny(E, &self.weight);
            }
        };

        nodes: SaintSlotMap(N) = .{},
        edges: SaintSlotMap(Edge) = .{},

        pub fn init() Self {
            return .{};
        }
        pub fn default() Self {
            return .{};
        }

        pub fn add_node(self: *Self, data: N) SaintHandle {
            return self.nodes.insert(data);
        }

        pub fn add_edge(self: *Self, from: SaintHandle, to: SaintHandle, weight: E) SaintHandle {
            return self.edges.insert(.{ .from = from, .to = to, .weight = weight });
        }

        pub fn remove_node(self: *Self, h: SaintHandle) bool {
            return self.nodes.remove(h);
        }

        pub fn get(self: *const Self, h: SaintHandle) SaintOption(N) {
            return self.nodes.get(h);
        }

        pub fn neighbors(self: *const Self, h: SaintHandle) SaintList(SaintHandle) {
            var out = SaintList(SaintHandle).init();
            if (self.nodes.getConstPtr(h) == null) return out;
            for (self.edges.slots.items) |slot| {
                if (slot.occupied and SaintHandle.eql(slot.value.from, h)) {
                    if (self.nodes.getConstPtr(slot.value.to) != null) {
                        out.push(slot.value.to);
                    }
                }
            }
            return out;
        }

        pub fn node_count(self: *const Self) i64 {
            return self.nodes.len();
        }

        pub fn clone(self: *const Self) Self {
            return .{ .nodes = self.nodes.clone(), .edges = self.edges.clone() };
        }

        pub fn deinit(self: *Self) void {
            self.nodes.deinit();
            self.edges.deinit();
        }
    };
}

pub fn SaintTree(comptime T: type) type {
    return struct {
        const Self = @This();
        const Node = struct {
            data: T,
            parent_h: ?SaintHandle = null,
            child_list: SaintList(SaintHandle) = .{},

            pub fn clone(self: Node) Node {
                return .{
                    .data = cloneAny(T, self.data),
                    .parent_h = self.parent_h,
                    .child_list = self.child_list.clone(),
                };
            }
            pub fn deinit(self: *Node) void {
                deinitAny(T, &self.data);
                self.child_list.deinit();
            }
        };

        nodes: SaintSlotMap(Node) = .{},

        pub fn init() Self {
            return .{};
        }
        pub fn default() Self {
            return .{};
        }

        pub fn add_root(self: *Self, data: T) SaintHandle {
            return self.nodes.insert(.{ .data = data, .parent_h = null });
        }

        pub fn add_child(self: *Self, parent_h: SaintHandle, data: T) SaintHandle {
            const child_h = self.nodes.insert(.{ .data = data, .parent_h = parent_h });
            if (self.nodes.getPtr(parent_h)) |p| {
                p.child_list.push(child_h);
            }
            return child_h;
        }

        pub fn parent(self: *const Self, h: SaintHandle) SaintOption(SaintHandle) {
            if (self.nodes.getConstPtr(h)) |n| {
                if (n.parent_h) |ph| {
                    if (self.nodes.getConstPtr(ph) != null) return .{ .some = ph };
                }
            }
            return .none;
        }

        pub fn children(self: *const Self, h: SaintHandle) SaintList(SaintHandle) {
            var out = SaintList(SaintHandle).init();
            if (self.nodes.getConstPtr(h)) |n| {
                for (n.child_list.constSlice()) |ch| {
                    if (self.nodes.getConstPtr(ch) != null) out.push(ch);
                }
            }
            return out;
        }

        pub fn get(self: *const Self, h: SaintHandle) SaintOption(T) {
            if (self.nodes.getConstPtr(h)) |n| {
                return .{ .some = cloneAny(T, n.data) };
            }
            return .none;
        }

        pub fn remove(self: *Self, h: SaintHandle) bool {
            return self.nodes.remove(h);
        }

        pub fn clone(self: *const Self) Self {
            return .{ .nodes = self.nodes.clone() };
        }

        pub fn deinit(self: *Self) void {
            self.nodes.deinit();
        }
    };
}

pub fn SaintLinkedList(comptime T: type) type {
    return struct {
        const Self = @This();
        const Node = struct {
            data: T,
            prev: ?SaintHandle = null,
            next: ?SaintHandle = null,

            pub fn clone(self: Node) Node {
                return .{ .data = cloneAny(T, self.data), .prev = self.prev, .next = self.next };
            }
            pub fn deinit(self: *Node) void {
                deinitAny(T, &self.data);
            }
        };

        nodes: SaintSlotMap(Node) = .{},
        head: ?SaintHandle = null,
        tail: ?SaintHandle = null,

        pub fn init() Self {
            return .{};
        }
        pub fn default() Self {
            return .{};
        }

        pub fn push_back(self: *Self, data: T) SaintHandle {
            const h = self.nodes.insert(.{ .data = data, .prev = self.tail, .next = null });
            if (self.tail) |th| {
                if (self.nodes.getPtr(th)) |t| t.next = h;
            } else {
                self.head = h;
            }
            self.tail = h;
            return h;
        }

        pub fn push_front(self: *Self, data: T) SaintHandle {
            const h = self.nodes.insert(.{ .data = data, .prev = null, .next = self.head });
            if (self.head) |hh| {
                if (self.nodes.getPtr(hh)) |hd| hd.prev = h;
            } else {
                self.tail = h;
            }
            self.head = h;
            return h;
        }

        pub fn pop_front(self: *Self) SaintOption(T) {
            const hh = self.head orelse return .none;
            const node = self.nodes.getConstPtr(hh) orelse return .none;
            const val = cloneAny(T, node.data);
            const next_h = node.next;
            _ = self.nodes.remove(hh);
            self.head = next_h;
            if (next_h) |nh| {
                if (self.nodes.getPtr(nh)) |n| n.prev = null;
            } else {
                self.tail = null;
            }
            return .{ .some = val };
        }

        pub fn pop_back(self: *Self) SaintOption(T) {
            const th = self.tail orelse return .none;
            const node = self.nodes.getConstPtr(th) orelse return .none;
            const val = cloneAny(T, node.data);
            const prev_h = node.prev;
            _ = self.nodes.remove(th);
            self.tail = prev_h;
            if (prev_h) |ph| {
                if (self.nodes.getPtr(ph)) |p| p.next = null;
            } else {
                self.head = null;
            }
            return .{ .some = val };
        }

        pub fn get(self: *const Self, h: SaintHandle) SaintOption(T) {
            if (self.nodes.getConstPtr(h)) |n| return .{ .some = cloneAny(T, n.data) };
            return .none;
        }

        pub fn remove(self: *Self, h: SaintHandle) bool {
            const node = self.nodes.getConstPtr(h) orelse return false;
            const prev_h = node.prev;
            const next_h = node.next;
            if (prev_h) |ph| {
                if (self.nodes.getPtr(ph)) |p| p.next = next_h;
            } else {
                self.head = next_h;
            }
            if (next_h) |nh| {
                if (self.nodes.getPtr(nh)) |n| n.prev = prev_h;
            } else {
                self.tail = prev_h;
            }
            return self.nodes.remove(h);
        }

        pub fn len(self: *const Self) i64 {
            return self.nodes.len();
        }

        pub fn clone(self: *const Self) Self {
            return .{ .nodes = self.nodes.clone(), .head = self.head, .tail = self.tail };
        }

        pub fn deinit(self: *Self) void {
            self.nodes.deinit();
        }
    };
}

// =============================================================================
// Concurrency Primitives: RingBuffer (Lock-Free), Channel, Atomic, Auto-Locks
// =============================================================================

/// Lock-free fixed-capacity ring buffer (SPSC & MPSC safe via atomic sequence slots).
pub fn SaintRingBuffer(comptime T: type, comptime N: usize) type {
    return struct {
        const Self = @This();
        const Slot = struct {
            seq: usize,
            data: T,
        };

        slots: [N]Slot = blk: {
            var arr: [N]Slot = undefined;
            for (&arr, 0..) |*s, i| {
                s.* = .{ .seq = i, .data = undefined };
            }
            break :blk arr;
        },
        head: usize = 0,
        tail: usize = 0,

        pub fn init() Self {
            return .{};
        }
        pub fn default() Self {
            return .{};
        }

        pub fn push(self: *Self, val: T) bool {
            while (true) {
                const pos = @atomicLoad(usize, &self.tail, .monotonic);
                const slot = &self.slots[pos % N];
                const seq = @atomicLoad(usize, &slot.seq, .acquire);
                const diff = @as(isize, @bitCast(seq -% pos));
                if (diff == 0) {
                    if (@cmpxchgWeak(usize, &self.tail, pos, pos +% 1, .monotonic, .monotonic) == null) {
                        slot.data = val;
                        @atomicStore(usize, &slot.seq, pos +% 1, .release);
                        return true;
                    }
                } else if (diff < 0) {
                    var v_tmp = val;
                    deinitAny(T, &v_tmp);
                    return false; // Full
                }
            }
        }

        pub fn pop(self: *Self) SaintOption(T) {
            while (true) {
                const pos = @atomicLoad(usize, &self.head, .monotonic);
                const slot = &self.slots[pos % N];
                const seq = @atomicLoad(usize, &slot.seq, .acquire);
                const diff = @as(isize, @bitCast(seq -% (pos +% 1)));
                if (diff == 0) {
                    if (@cmpxchgWeak(usize, &self.head, pos, pos +% 1, .monotonic, .monotonic) == null) {
                        const val = slot.data;
                        @atomicStore(usize, &slot.seq, pos +% N, .release);
                        return .{ .some = val };
                    }
                } else if (diff < 0) {
                    return .none; // Empty
                }
            }
        }

        pub fn len(self: *const Self) i64 {
            const t = @atomicLoad(usize, &self.tail, .acquire);
            const h = @atomicLoad(usize, &self.head, .acquire);
            return @intCast(t -% h);
        }

        pub fn is_empty(self: *const Self) bool {
            return self.len() == 0;
        }

        pub fn is_full(self: *const Self) bool {
            return self.len() >= @as(i64, @intCast(N));
        }

        pub fn deinit(self: *Self) void {
            while (true) {
                var item = self.pop();
                switch (item) {
                    .some => |*v| deinitAny(T, v),
                    .none => break,
                }
            }
        }
    };
}

/// Thread-safe MPMC Channel using std.Io.Mutex + std.Io.Condition.
pub fn SaintChannel(comptime T: type) type {
    return struct {
        const Self = @This();
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        queue: std.ArrayList(T) = .empty,
        closed: bool = false,

        pub fn init() Self {
            return .{};
        }
        pub fn default() Self {
            return .{};
        }

        pub fn send(self: *Self, val: T) void {
            self.mutex.lockUncancelable(rt_io);
            defer self.mutex.unlock(rt_io);
            if (self.closed) {
                var tmp = val;
                deinitAny(T, &tmp);
                return;
            }
            self.queue.append(allocator(), val) catch @panic("SaintLang OOM");
            self.cond.signal(rt_io);
        }

        pub fn recv(self: *Self) SaintOption(T) {
            self.mutex.lockUncancelable(rt_io);
            defer self.mutex.unlock(rt_io);
            while (self.queue.items.len == 0 and !self.closed) {
                self.cond.waitUncancelable(rt_io, &self.mutex);
            }
            if (self.queue.items.len == 0) return .none;
            const val = self.queue.orderedRemove(0);
            return .{ .some = val };
        }

        pub fn try_recv(self: *Self) SaintOption(T) {
            self.mutex.lockUncancelable(rt_io);
            defer self.mutex.unlock(rt_io);
            if (self.queue.items.len == 0) return .none;
            return .{ .some = self.queue.orderedRemove(0) };
        }

        pub fn close(self: *Self) void {
            self.mutex.lockUncancelable(rt_io);
            defer self.mutex.unlock(rt_io);
            self.closed = true;
            self.cond.broadcast(rt_io);
        }

        pub fn deinit(self: *Self) void {
            for (self.queue.items) |*item| deinitAny(T, item);
            self.queue.deinit(allocator());
        }
    };
}

/// Explicit Atomic<T> wrapper for primitives.
pub fn SaintAtomic(comptime T: type) type {
    return struct {
        const Self = @This();
        val: std.atomic.Value(T),

        pub fn init(v: T) Self {
            return .{ .val = .init(v) };
        }
        pub fn default() Self {
            return .{ .val = .init(defaultAny(T)) };
        }
        pub fn load(self: *const Self) T {
            return self.val.load(.seq_cst);
        }
        pub fn store(self: *Self, v: T) void {
            self.val.store(v, .seq_cst);
        }
        pub fn fetch_add(self: *Self, delta: T) T {
            return self.val.fetchAdd(delta, .seq_cst);
        }
    };
}

/// Compiler-inferred Mutex wrapper for shared mutated structs in `parallel`.
pub fn SaintMutex(comptime T: type) type {
    return struct {
        const Self = @This();
        mutex: std.Io.Mutex = .init,
        data: T,

        pub fn init(v: T) Self {
            return .{ .data = v };
        }
        pub fn lock(self: *Self) void {
            self.mutex.lockUncancelable(rt_io);
        }
        pub fn unlock(self: *Self) void {
            self.mutex.unlock(rt_io);
        }
        pub fn deinit(self: *Self) void {
            deinitAny(T, &self.data);
        }
    };
}

/// Compiler-inferred RwLock wrapper for read-heavy shared structs in `parallel`.
pub fn SaintRwLock(comptime T: type) type {
    return struct {
        const Self = @This();
        rw: std.Io.RwLock = .init,
        data: T,

        pub fn init(v: T) Self {
            return .{ .data = v };
        }
        pub fn lock(self: *Self) void {
            self.rw.lockUncancelable(rt_io);
        }
        pub fn unlock(self: *Self) void {
            self.rw.unlock(rt_io);
        }
        pub fn lockShared(self: *Self) void {
            self.rw.lockSharedUncancelable(rt_io);
        }
        pub fn unlockShared(self: *Self) void {
            self.rw.unlockShared(rt_io);
        }
        pub fn deinit(self: *Self) void {
            deinitAny(T, &self.data);
        }
    };
}

// =============================================================================
// Background Task Runtime (`bg` / `sync` / `sync_wait`)
// =============================================================================

var bg_mutex: std.Io.Mutex = .init;
var bg_cond: std.Io.Condition = .init;
var bg_pending: usize = 0;
var bg_ready_events: usize = 0;
var bg_threads: std.ArrayList(std.Thread) = .empty;

pub fn initBgRuntime() void {}

pub fn deinitBgRuntime() void {
    for (bg_threads.items) |t| {
        t.join();
    }
    bg_threads.deinit(allocator());
    bg_threads = .empty;
    bg_pending = 0;
    bg_ready_events = 0;
}

pub fn bgRegisterThread(t: std.Thread) void {
    bg_mutex.lockUncancelable(rt_io);
    defer bg_mutex.unlock(rt_io);
    bg_threads.append(allocator(), t) catch @panic("SaintLang OOM");
}

pub fn bgTaskStart() void {
    bg_mutex.lockUncancelable(rt_io);
    defer bg_mutex.unlock(rt_io);
    bg_pending += 1;
}

pub fn bgTaskFinish() void {
    bg_mutex.lockUncancelable(rt_io);
    defer bg_mutex.unlock(rt_io);
    if (bg_pending > 0) bg_pending -= 1;
    bg_ready_events += 1;
    bg_cond.broadcast(rt_io);
}

pub fn bgWaitForAny() void {
    bg_mutex.lockUncancelable(rt_io);
    defer bg_mutex.unlock(rt_io);
    while (bg_ready_events == 0 and bg_pending > 0) {
        bg_cond.waitUncancelable(rt_io, &bg_mutex);
    }
    bg_ready_events = 0;
}

pub fn bgClearReadyEvents() void {
    bg_mutex.lockUncancelable(rt_io);
    defer bg_mutex.unlock(rt_io);
    bg_ready_events = 0;
}

pub fn BgSlot(comptime T: type) type {
    return struct {
        const Self = @This();
        mutex: std.Io.Mutex = .init,
        ready: bool = false,
        result: ?T = null,

        pub fn store(self: *Self, val: T) void {
            self.mutex.lockUncancelable(rt_io);
            if (self.result) |*old| deinitAny(T, old);
            self.result = val;
            self.ready = true;
            self.mutex.unlock(rt_io);
            bgTaskFinish();
        }

        pub fn takeReady(self: *Self) ?T {
            self.mutex.lockUncancelable(rt_io);
            defer self.mutex.unlock(rt_io);
            if (!self.ready) return null;
            self.ready = false;
            const v = self.result;
            self.result = null;
            return v;
        }

        pub fn deinit(self: *Self) void {
            self.mutex.lockUncancelable(rt_io);
            defer self.mutex.unlock(rt_io);
            if (self.result) |*old| {
                deinitAny(T, old);
                self.result = null;
            }
            self.ready = false;
        }
    };
}

// =============================================================================
// File I/O, Typestate File<Open>, Subprocesses & Process<Running>
// =============================================================================

pub const SaintOpenFile = struct {
    path: SaintString,
    is_open: bool = true,

    pub fn open(path: SaintString) SaintResult(SaintOpenFile, SaintString) {
        // Verify file exists or can be opened.
        const f = std.Io.Dir.cwd().openFile(rt_io, path.data, .{}) catch |err| {
            const msg = std.fmt.allocPrint(allocator(), "File::open('{s}') failed: {s}", .{ path.data, @errorName(err) }) catch @panic("SaintLang OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        f.close(rt_io);
        return .{ .ok = .{ .path = path.clone(), .is_open = true } };
    }

    pub fn read_text(self: *const SaintOpenFile) SaintResult(SaintString, SaintString) {
        return SaintFile.read_text(self.path);
    }

    pub fn write_text(self: *const SaintOpenFile, content: SaintString) SaintResult(void, SaintString) {
        return SaintFile.write_text(self.path, content);
    }

    pub fn close(self: *SaintOpenFile) void {
        if (self.is_open) {
            self.path.deinit();
            self.is_open = false;
        }
    }

    pub fn deinit(self: *SaintOpenFile) void {
        self.close();
    }
};

pub const SaintFile = struct {
    pub fn open(path: SaintString) SaintResult(SaintOpenFile, SaintString) {
        return SaintOpenFile.open(path);
    }

    pub fn read_text(path: SaintString) SaintResult(SaintString, SaintString) {
        const data = std.Io.Dir.cwd().readFileAlloc(rt_io, path.data, allocator(), .unlimited) catch |err| {
            const msg = std.fmt.allocPrint(allocator(), "File::read_text('{s}') failed: {s}", .{ path.data, @errorName(err) }) catch @panic("SaintLang OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        return .{ .ok = SaintString.fromOwned(data) };
    }

    pub fn write_text(path: SaintString, content: SaintString) SaintResult(void, SaintString) {
        std.Io.Dir.cwd().writeFile(rt_io, .{
            .sub_path = path.data,
            .data = content.data,
        }) catch |err| {
            const msg = std.fmt.allocPrint(allocator(), "File::write_text('{s}') failed: {s}", .{ path.data, @errorName(err) }) catch @panic("SaintLang OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        return .{ .ok = {} };
    }
};

pub const SaintProcess = struct {
    child: std.process.Child,
    running: bool = true,

    pub fn wait(self: *SaintProcess) SaintResult(i64, SaintString) {
        if (!self.running) return .{ .err = SaintString.fromLiteral("process already waited") };
        self.running = false;
        const term = self.child.wait(rt_io) catch |err| {
            const msg = std.fmt.allocPrint(allocator(), "Process::wait() failed: {s}", .{@errorName(err)}) catch @panic("SaintLang OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        return .{ .ok = SaintCmd.termToStatus(term) };
    }

    pub fn deinit(self: *SaintProcess) void {
        if (self.running) {
            self.child.kill(rt_io);
            self.running = false;
        }
    }
};

pub const SaintCmdOutput = struct {
    stdout: SaintString,
    stderr: SaintString,
    status: i64,

    pub fn clone(self: SaintCmdOutput) SaintCmdOutput {
        return .{
            .stdout = self.stdout.clone(),
            .stderr = self.stderr.clone(),
            .status = self.status,
        };
    }

    pub fn deinit(self: *SaintCmdOutput) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }
};

pub const SaintCmd = struct {
    pub const Stage = struct {
        prog: SaintString,
        args: SaintList(SaintString),

        pub fn deinit(self: *Stage) void {
            self.prog.deinit();
            self.args.deinit();
        }
    };

    stages: std.ArrayList(Stage) = .empty,

    pub fn init(prog: SaintString, args: SaintList(SaintString)) SaintCmd {
        var c = SaintCmd{};
        c.stages.append(allocator(), .{
            .prog = prog,
            .args = args,
        }) catch @panic("SaintLang OOM");
        return c;
    }

    pub fn pipe(self: *SaintCmd, next_in: SaintCmd) SaintCmd {
        var next = next_in;
        var combined = SaintCmd{};
        combined.stages.appendSlice(allocator(), self.stages.items) catch @panic("SaintLang OOM");
        combined.stages.appendSlice(allocator(), next.stages.items) catch @panic("SaintLang OOM");
        self.stages.clearRetainingCapacity();
        self.stages.deinit(allocator());
        next.stages.clearRetainingCapacity();
        next.stages.deinit(allocator());
        return combined;
    }

    pub fn deinit(self: *SaintCmd) void {
        for (self.stages.items) |*st| {
            st.deinit();
        }
        self.stages.deinit(allocator());
    }

    pub fn spawn(self: *SaintCmd) SaintResult(SaintProcess, SaintString) {
        defer self.deinit();
        if (self.stages.items.len == 0) {
            return .{ .err = SaintString.fromLiteral("empty command") };
        }
        const alloc = allocator();
        const stage = self.stages.items[0];
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(alloc);
        argv.append(alloc, stage.prog.data) catch @panic("SaintLang OOM");
        for (stage.args.constSlice()) |a| {
            argv.append(alloc, a.data) catch @panic("SaintLang OOM");
        }
        const child = std.process.spawn(rt_io, .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| {
            const msg = std.fmt.allocPrint(alloc, "cmd('{s}').spawn() failed: {s}", .{ stage.prog.data, @errorName(err) }) catch @panic("SaintLang OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        return .{ .ok = .{ .child = child, .running = true } };
    }

    pub fn output(self: *SaintCmd) SaintResult(SaintCmdOutput, SaintString) {
        defer self.deinit();

        if (self.stages.items.len == 0) {
            return .{ .err = SaintString.fromLiteral("empty command") };
        }

        const alloc = allocator();
        var prev_stdout: ?[]u8 = null;
        defer if (prev_stdout) |ps| alloc.free(ps);

        var last_stderr: []u8 = alloc.dupe(u8, "") catch @panic("SaintLang OOM");
        var last_status: i64 = 0;

        for (self.stages.items, 0..) |stage, idx| {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(alloc);

            argv.append(alloc, stage.prog.data) catch @panic("SaintLang OOM");
            for (stage.args.constSlice()) |a| {
                argv.append(alloc, a.data) catch @panic("SaintLang OOM");
            }

            if (idx == 0) {
                const res = std.process.run(alloc, rt_io, .{
                    .argv = argv.items,
                }) catch |err| {
                    alloc.free(last_stderr);
                    const msg = std.fmt.allocPrint(alloc, "cmd('{s}') failed: {s}", .{ stage.prog.data, @errorName(err) }) catch @panic("SaintLang OOM");
                    return .{ .err = SaintString.fromOwned(msg) };
                };
                prev_stdout = res.stdout;
                alloc.free(last_stderr);
                last_stderr = res.stderr;
                last_status = termToStatus(res.term);
            } else {
                var child = std.process.spawn(rt_io, .{
                    .argv = argv.items,
                    .stdin = .pipe,
                    .stdout = .pipe,
                    .stderr = .pipe,
                }) catch |err| {
                    alloc.free(last_stderr);
                    const msg = std.fmt.allocPrint(alloc, "cmd('{s}') failed: {s}", .{ stage.prog.data, @errorName(err) }) catch @panic("SaintLang OOM");
                    return .{ .err = SaintString.fromOwned(msg) };
                };
                defer child.kill(rt_io);

                if (child.stdin) |stdin_file| {
                    if (prev_stdout) |input_bytes| {
                        var write_buf: [1024]u8 = undefined;
                        var w = stdin_file.writer(rt_io, &write_buf);
                        w.interface.writeAll(input_bytes) catch {};
                        w.interface.flush() catch {};
                    }
                    stdin_file.close(rt_io);
                    child.stdin = null;
                }

                var multi_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
                var multi: std.Io.File.MultiReader = undefined;
                multi.init(alloc, rt_io, multi_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
                defer multi.deinit();

                while (multi.fill(64, .none)) |_| {} else |err| switch (err) {
                    error.EndOfStream => {},
                    else => {
                        alloc.free(last_stderr);
                        const msg = std.fmt.allocPrint(alloc, "cmd('{s}') pipe read failed", .{stage.prog.data}) catch @panic("SaintLang OOM");
                        return .{ .err = SaintString.fromOwned(msg) };
                    },
                }

                const term = child.wait(rt_io) catch |err| {
                    alloc.free(last_stderr);
                    const msg = std.fmt.allocPrint(alloc, "cmd('{s}') wait failed: {s}", .{ stage.prog.data, @errorName(err) }) catch @panic("SaintLang OOM");
                    return .{ .err = SaintString.fromOwned(msg) };
                };

                const next_stdout = multi.toOwnedSlice(0) catch @panic("SaintLang OOM");
                const next_stderr = multi.toOwnedSlice(1) catch @panic("SaintLang OOM");

                if (prev_stdout) |ps| alloc.free(ps);
                prev_stdout = next_stdout;
                alloc.free(last_stderr);
                last_stderr = next_stderr;
                last_status = termToStatus(term);
            }
        }

        const final_stdout = prev_stdout orelse (alloc.dupe(u8, "") catch @panic("SaintLang OOM"));
        prev_stdout = null;

        return .{ .ok = .{
            .stdout = SaintString.fromOwned(final_stdout),
            .stderr = SaintString.fromOwned(last_stderr),
            .status = last_status,
        } };
    }

    pub fn termToStatus(term: std.process.Child.Term) i64 {
        return switch (term) {
            .exited => |code| @intCast(code),
            .signal => |sig| -@as(i64, @intCast(@intFromEnum(sig))),
            else => -1,
        };
    }
};

pub fn checkRange(val: i64, min: i64, max: i64) i64 {
    if (val < min or val > max) {
        @panic("SaintLang @runtime_check range contract failed!");
    }
    return val;
}

pub fn print(val: anytype) void {
    const T = @TypeOf(val);
    var buf: [1024]u8 = undefined;
    var writer_state: std.Io.File.Writer = .init(.stdout(), rt_io, &buf);
    const w = &writer_state.interface;

    if (T == SaintString) {
        w.writeAll(val.data) catch {};
        w.writeByte('\n') catch {};
    } else if (T == *const SaintString or T == *SaintString) {
        w.writeAll(val.data) catch {};
        w.writeByte('\n') catch {};
    } else if (T == bool) {
        w.writeAll(if (val) "true\n" else "false\n") catch {};
    } else if (T == u8) {
        w.print("{c}\n", .{val}) catch {};
    } else {
        w.print("{any}\n", .{val}) catch {};
    }
    w.flush() catch {};
}

pub fn printErr(msg: SaintString) void {
    var buf: [512]u8 = undefined;
    var writer_state: std.Io.File.Writer = .init(.stderr(), rt_io, &buf);
    const w = &writer_state.interface;
    w.print("error: {s}\n", .{msg.data}) catch {};
    w.flush() catch {};
}
