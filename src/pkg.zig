const std = @import("std");

pub const ProjectKind = enum {
    cli,
    app,
    lib,
};

pub const Dependency = struct {
    name: []const u8,
    path: ?[]const u8 = null,
    git: ?[]const u8 = null,
};

pub const PkgManifest = struct {
    name: []const u8 = "app",
    version: []const u8 = "0.1.0",
    kind: ProjectKind = .cli,
    entry: []const u8 = "src/main.st",
    warn_implicit_default: bool = false,
    warn_auto_lock: bool = false,
    dependencies: []Dependency = &.{},

    pub fn parse(allocator: std.mem.Allocator, content: []const u8) !PkgManifest {
        var m = PkgManifest{};
        var deps: std.ArrayList(Dependency) = .empty;
        var section: enum { none, package, dependencies, build } = .none;

        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;

            if (line[0] == '[' and line[line.len - 1] == ']') {
                const sec = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
                if (std.mem.eql(u8, sec, "package")) {
                    section = .package;
                } else if (std.mem.eql(u8, sec, "dependencies")) {
                    section = .dependencies;
                } else if (std.mem.eql(u8, sec, "build")) {
                    section = .build;
                } else {
                    section = .none;
                }
                continue;
            }

            const eq_pos = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq_pos], " \t");
            const val = std.mem.trim(u8, line[eq_pos + 1 ..], " \t");

            switch (section) {
                .package => {
                    if (std.mem.eql(u8, key, "name")) m.name = try allocator.dupe(u8, unquote(val));
                    if (std.mem.eql(u8, key, "version")) m.version = try allocator.dupe(u8, unquote(val));
                    if (std.mem.eql(u8, key, "entry")) m.entry = try allocator.dupe(u8, unquote(val));
                    if (std.mem.eql(u8, key, "kind")) {
                        const k = unquote(val);
                        if (std.mem.eql(u8, k, "app")) m.kind = .app else if (std.mem.eql(u8, k, "lib")) m.kind = .lib else m.kind = .cli;
                    }
                },
                .build => {
                    if (std.mem.eql(u8, key, "warn_implicit_default")) m.warn_implicit_default = std.mem.eql(u8, val, "true");
                    if (std.mem.eql(u8, key, "warn_auto_lock")) m.warn_auto_lock = std.mem.eql(u8, val, "true");
                },
                .dependencies => {
                    var dep = Dependency{ .name = try allocator.dupe(u8, key) };
                    if (extractInlineField(val, "path")) |p| {
                        dep.path = try allocator.dupe(u8, p);
                    }
                    if (extractInlineField(val, "git")) |g| {
                        dep.git = try allocator.dupe(u8, g);
                    }
                    try deps.append(allocator, dep);
                },
                .none => {},
            }
        }

        m.dependencies = try deps.toOwnedSlice(allocator);
        return m;
    }

    pub fn formatToml(self: *const PkgManifest, allocator: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const kind_str = @tagName(self.kind);
        try out.appendSlice(allocator, "[package]\n");
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "name = \"{s}\"\n", .{self.name}));
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "version = \"{s}\"\n", .{self.version}));
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "kind = \"{s}\"\n", .{kind_str}));
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "entry = \"{s}\"\n\n", .{self.entry}));

        try out.appendSlice(allocator, "[build]\n");
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "warn_implicit_default = {s}\n", .{if (self.warn_implicit_default) "true" else "false"}));
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "warn_auto_lock = {s}\n\n", .{if (self.warn_auto_lock) "true" else "false"}));

        try out.appendSlice(allocator, "[dependencies]\n");
        for (self.dependencies) |dep| {
            if (dep.path) |p| {
                try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{s} = {{ path = \"{s}\" }}\n", .{ dep.name, p }));
            } else if (dep.git) |g| {
                try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{s} = {{ git = \"{s}\" }}\n", .{ dep.name, g }));
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn formatLock(self: *const PkgManifest, allocator: std.mem.Allocator) ![]const u8 {
        // Deterministic sorted pkg.lock
        const sorted = try allocator.dupe(Dependency, self.dependencies);
        std.mem.sort(Dependency, sorted, {}, struct {
            fn lessThan(_: void, a: Dependency, b: Dependency) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(allocator, "# Generated deterministically by saint\nversion = 1\n\n");
        for (sorted) |dep| {
            try out.appendSlice(allocator, "[[package]]\n");
            try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "name = \"{s}\"\n", .{dep.name}));
            if (dep.path) |p| {
                try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "source = \"path+{s}\"\n\n", .{p}));
            } else if (dep.git) |g| {
                try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "source = \"git+{s}\"\n\n", .{g}));
            }
        }
        return out.toOwnedSlice(allocator);
    }
};

pub fn scaffoldProject(allocator: std.mem.Allocator, io: std.Io, name: []const u8, kind: ProjectKind) !void {
    const cwd = std.Io.Dir.cwd();
    const src_dir = try std.fmt.allocPrint(allocator, "{s}/src", .{name});
    defer allocator.free(src_dir);
    try cwd.createDirPath(io, src_dir);

    const entry_rel = if (kind == .lib) "src/lib.st" else "src/main.st";
    const manifest = PkgManifest{
        .name = name,
        .version = "0.1.0",
        .kind = kind,
        .entry = entry_rel,
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const toml_text = try manifest.formatToml(arena.allocator());
    const lock_text = try manifest.formatLock(arena.allocator());

    const toml_path = try std.fmt.allocPrint(arena.allocator(), "{s}/pkg.toml", .{name});
    const lock_path = try std.fmt.allocPrint(arena.allocator(), "{s}/pkg.lock", .{name});
    const entry_path = try std.fmt.allocPrint(arena.allocator(), "{s}/{s}", .{ name, entry_rel });

    try cwd.writeFile(io, .{ .sub_path = toml_path, .data = toml_text });
    try cwd.writeFile(io, .{ .sub_path = lock_path, .data = lock_text });

    const starter = switch (kind) {
        .cli =>
        \\fn main() {
        \\    print("Hello from SaintLang CLI!")
        \\}
        \\
        \\@test
        \\fn test_basic() {
        \\    comptime assert(1 + 1 == 2)
        \\}
        \\
        ,
        .app =>
        \\fn main() {
        \\    window("SaintLang App", 800, 600) {
        \\        view {
        \\            label("Hello from SaintLang App!")
        \\        }
        \\    }
        \\}
        \\
        ,
        .lib =>
        \\pub fn add(a: int, b: int) -> int {
        \\    return a + b
        \\}
        \\
        \\@test
        \\fn test_add() {
        \\    let r = add(2, 3)
        \\    if r != 5 {
        \\        print("FAIL")
        \\    }
        \\}
        \\
        ,
    };
    try cwd.writeFile(io, .{ .sub_path = entry_path, .data = starter });
}

pub fn addDependency(
    allocator: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    dep_name: []const u8,
    path_opt: ?[]const u8,
    git_opt: ?[]const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();

    const toml_path = if (std.mem.eql(u8, project_dir, "."))
        "pkg.toml"
    else
        try std.fmt.allocPrint(a, "{s}/pkg.toml", .{project_dir});
    const lock_path = if (std.mem.eql(u8, project_dir, "."))
        "pkg.lock"
    else
        try std.fmt.allocPrint(a, "{s}/pkg.lock", .{project_dir});

    const raw = try cwd.readFileAlloc(io, toml_path, a, .unlimited);
    var manifest = try PkgManifest.parse(a, raw);

    var deps: std.ArrayList(Dependency) = .empty;
    var updated = false;
    for (manifest.dependencies) |d| {
        if (std.mem.eql(u8, d.name, dep_name)) {
            try deps.append(a, .{ .name = dep_name, .path = path_opt, .git = git_opt });
            updated = true;
        } else {
            try deps.append(a, d);
        }
    }
    if (!updated) {
        try deps.append(a, .{ .name = dep_name, .path = path_opt, .git = git_opt });
    }
    manifest.dependencies = try deps.toOwnedSlice(a);

    try cwd.writeFile(io, .{ .sub_path = toml_path, .data = try manifest.formatToml(a) });
    try cwd.writeFile(io, .{ .sub_path = lock_path, .data = try manifest.formatLock(a) });
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') return s[1 .. s.len - 1];
    return s;
}

fn extractInlineField(table: []const u8, field: []const u8) ?[]const u8 {
    const idx = std.mem.indexOf(u8, table, field) orelse return null;
    const after = table[idx + field.len ..];
    const eq = std.mem.indexOfScalar(u8, after, '=') orelse return null;
    const rest = std.mem.trim(u8, after[eq + 1 ..], " \t}");
    if (rest.len >= 2 and rest[0] == '"') {
        if (std.mem.indexOfScalarPos(u8, rest, 1, '"')) |end_q| {
            return rest[1..end_q];
        }
    }
    return null;
}

test "pkg.toml parse and deterministic pkg.lock" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const toml =
        \\[package]
        \\name = "demo"
        \\version = "0.2.0"
        \\kind = "cli"
        \\entry = "src/main.st"
        \\
        \\[build]
        \\warn_auto_lock = true
        \\
        \\[dependencies]
        \\zeta = { path = "../zeta" }
        \\alpha = { git = "https://example.com/alpha.git" }
    ;
    const m = try PkgManifest.parse(a, toml);
    try std.testing.expectEqualStrings("demo", m.name);
    try std.testing.expect(m.warn_auto_lock);
    try std.testing.expectEqual(@as(usize, 2), m.dependencies.len);

    const lock = try m.formatLock(a);
    const alpha_pos = std.mem.indexOf(u8, lock, "alpha").?;
    const zeta_pos = std.mem.indexOf(u8, lock, "zeta").?;
    try std.testing.expect(alpha_pos < zeta_pos);
}
