const std = @import("std");
const span_mod = @import("span.zig");
const Span = span_mod.Span;
const Diagnostics = span_mod.Diagnostics;
const Lexer = @import("lexer.zig").Lexer;
const Parser = @import("parser.zig").Parser;
const ast = @import("ast.zig");

pub const ModuleId = u32;

pub const Module = struct {
    id: ModuleId,
    name: []const u8,
    file_path: []const u8,
    program: ast.Program,
    imported_modules: []const ModuleId,
};

pub const LoadedProgram = struct {
    modules: []const Module,
    root_id: ModuleId,
};

pub const ModuleLoader = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: ?std.Io,
    diags: *Diagnostics,
    base_dir: []const u8,
    modules: std.ArrayList(Module) = .empty,
    path_to_id: std.StringHashMap(ModuleId),
    visiting: std.StringHashMap(void),

    pub fn init(
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        io: ?std.Io,
        diags: *Diagnostics,
        entry_path: []const u8,
    ) ModuleLoader {
        const dir = std.fs.path.dirname(entry_path) orelse ".";
        return .{
            .gpa = gpa,
            .arena = arena,
            .io = io,
            .diags = diags,
            .base_dir = dir,
            .path_to_id = std.StringHashMap(ModuleId).init(arena),
            .visiting = std.StringHashMap(void).init(arena),
        };
    }

    pub fn loadEntry(self: *ModuleLoader, entry_path: []const u8, entry_source: []const u8) !LoadedProgram {
        const root_id = try self.loadModuleFromSource(entry_path, "main", entry_source);
        return .{
            .modules = try self.modules.toOwnedSlice(self.arena),
            .root_id = root_id,
        };
    }

    fn loadModuleFromSource(
        self: *ModuleLoader,
        file_path: []const u8,
        mod_name: []const u8,
        source: []const u8,
    ) anyerror!ModuleId {
        if (self.path_to_id.get(file_path)) |existing| {
            return existing;
        }

        const owned_path = try self.arena.dupe(u8, file_path);
        const owned_src = try self.arena.dupe(u8, source);
        const owned_name = try self.arena.dupe(u8, mod_name);

        try self.visiting.put(owned_path, {});
        defer _ = self.visiting.remove(owned_path);

        const fid = try self.diags.addFile(owned_path, owned_src);
        var lexer = Lexer.init(self.gpa, fid, owned_src, self.diags);
        const tokens = try lexer.tokenize();
        defer self.gpa.free(tokens);

        var parser = Parser.init(self.arena, tokens, self.diags);
        const program = try parser.parseProgram();

        var imported: std.ArrayList(ModuleId) = .empty;
        for (program.imports) |imp| {
            if (imp.path.len > 0 and std.mem.eql(u8, imp.path[0], "std")) {
                // Built-in standard library namespace.
                continue;
            }
            const resolved = try self.resolveImportPath(imp.path, imp.span);
            if (resolved) |res_path| {
                if (self.visiting.contains(res_path)) {
                    self.diags.reportError(imp.span, "circular import detected involving '{s}'", .{res_path});
                    continue;
                }
                const dep_name = imp.path[imp.path.len - 1];
                if (self.path_to_id.get(res_path)) |existing_id| {
                    try imported.append(self.arena, existing_id);
                } else if (self.io) |io_inst| {
                    const dep_src = std.Io.Dir.cwd().readFileAlloc(io_inst, res_path, self.gpa, .unlimited) catch |err| {
                        self.diags.reportError(imp.span, "cannot open imported module '{s}': {s}", .{ res_path, @errorName(err) });
                        continue;
                    };
                    defer self.gpa.free(dep_src);
                    const dep_id = try self.loadModuleFromSource(res_path, dep_name, dep_src);
                    try imported.append(self.arena, dep_id);
                }
            }
        }

        const mod_id: ModuleId = @intCast(self.modules.items.len);
        try self.modules.append(self.arena, .{
            .id = mod_id,
            .name = owned_name,
            .file_path = owned_path,
            .program = program,
            .imported_modules = try imported.toOwnedSlice(self.arena),
        });
        try self.path_to_id.put(owned_path, mod_id);
        return mod_id;
    }

    fn resolveImportPath(self: *ModuleLoader, path_segs: []const []const u8, span: Span) !?[]const u8 {
        if (self.io == null) {
            self.diags.reportError(span, "file imports are unavailable in in-memory mode", .{});
            return null;
        }
        const io_inst = self.io.?;

        var rel_buf: std.ArrayList(u8) = .empty;
        for (path_segs, 0..) |seg, idx| {
            if (idx > 0) try rel_buf.append(self.arena, '/');
            try rel_buf.appendSlice(self.arena, seg);
        }
        try rel_buf.appendSlice(self.arena, ".st");
        const rel_file = try rel_buf.toOwnedSlice(self.arena);

        // 1. Try relative to entry file's directory.
        const candidate1 = if (std.mem.eql(u8, self.base_dir, "."))
            rel_file
        else
            try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ self.base_dir, rel_file });

        if (std.Io.Dir.cwd().access(io_inst, candidate1, .{})) |_| {
            return candidate1;
        } else |_| {}

        // 2. Try relative to project root (CWD).
        if (!std.mem.eql(u8, candidate1, rel_file)) {
            if (std.Io.Dir.cwd().access(io_inst, rel_file, .{})) |_| {
                return rel_file;
            } else |_| {}
        }

        self.diags.reportError(span, "cannot find module '{s}' (looked for '{s}')", .{ path_segs[path_segs.len - 1], candidate1 });
        return null;
    }
};
