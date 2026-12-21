const std = @import("std");
const builtin = @import("builtin");

var rt_io: std.Io = undefined;
var debug_alloc: std.heap.DebugAllocator(.{}) = .init;

pub fn initRuntime(io: std.Io) void {
    rt_io = io;
}

pub fn deinitRuntime() void {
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

pub const SaintString = struct {
    data: []const u8,
    owned: bool,

    pub fn fromLiteral(s: []const u8) SaintString {
        return .{ .data = s, .owned = false };
    }

    pub fn fromOwned(s: []u8) SaintString {
        return .{ .data = s, .owned = true };
    }

    pub fn default() SaintString {
        return fromLiteral("");
    }

    pub fn clone(self: SaintString) SaintString {
        const copy = allocator().dupe(u8, self.data) catch @panic("SaintLang OOM");
        return fromOwned(copy);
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

    pub fn concat(a: SaintString, b: SaintString) SaintString {
        const joined = std.mem.concat(allocator(), u8, &.{ a.data, b.data }) catch @panic("SaintLang OOM");
        return fromOwned(joined);
    }

    pub fn eql(a: SaintString, b: SaintString) bool {
        return std.mem.eql(u8, a.data, b.data);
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

        pub fn fromOwnedSlice(items: []const T) Self {
            var list = Self.init();
            list.items_list.appendSlice(allocator(), items) catch @panic("SaintLang OOM");
            return list;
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

pub const SaintFile = struct {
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

    fn termToStatus(term: std.process.Child.Term) i64 {
        return switch (term) {
            .exited => |code| @intCast(code),
            .signal => |sig| -@as(i64, @intCast(@intFromEnum(sig))),
            else => -1,
        };
    }
};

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
