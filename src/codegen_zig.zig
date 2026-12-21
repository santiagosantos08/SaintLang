const std = @import("std");
const ast = @import("ast.zig");
const modules_mod = @import("modules.zig");
const LoadedProgram = modules_mod.LoadedProgram;
const types_mod = @import("types.zig");
const Type = types_mod.Type;
const VarId = types_mod.VarId;
const checker_mod = @import("checker.zig");
const TypedProgram = checker_mod.TypedProgram;
const mvs_mod = @import("mvs.zig");
const MvsResult = mvs_mod.MvsResult;
const conc_mod = @import("concurrency.zig");
const ConcurrencyResult = conc_mod.ConcurrencyResult;
const react_mod = @import("reactivity.zig");
const ReactivityGraph = react_mod.ReactivityGraph;
const dce_mod = @import("dce.zig");
const Reachability = dce_mod.Reachability;

pub const embedded_runtime = @embedFile("runtime/saint_rt.zig");
pub const embedded_net = @embedFile("runtime/saint_net.zig");
pub const embedded_audio = @embedFile("runtime/saint_audio.zig");
pub const embedded_ui = @embedFile("runtime/saint_ui.zig");

pub const BuildOptions = struct {
    release: bool = false,
    target: ?[]const u8 = null,
    output_path: []const u8,
    cache_dir: []const u8 = ".saint-cache",
    uses_net: bool = false,
    uses_audio: bool = false,
    uses_ui: bool = false,
    link_libc: bool = false,
    c_libs: []const []const u8 = &.{},
};

pub const ZigCodegen = struct {
    allocator: std.mem.Allocator,
    typed: *const TypedProgram,
    mvs: *const MvsResult,
    conc: *const ConcurrencyResult,
    react: *const ReactivityGraph,
    reach: *const Reachability,
    out: std.ArrayList(u8) = .empty,
    indent: usize = 0,
    tmp_counter: usize = 0,
    /// True when emitting code inside a `react { ... }` block (routes temp strings to scratch arena).
    in_react: bool = false,
    /// Non-null when emitting code inside a parallel worker function (`ctx.v_<id>`).
    parallel_ctx_vars: ?*const std.AutoHashMap(VarId, void) = null,
    /// Bg-bound VarIds declared in the current function (committed at `sync` / `sync_wait`).
    fn_bg_vars: std.ArrayList(VarId) = .empty,
    /// When true, emit a parallel test runner `main()` executing all `@test` functions.
    test_mode: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        typed: *const TypedProgram,
        mvs: *const MvsResult,
        conc: *const ConcurrencyResult,
        react: *const ReactivityGraph,
        reach: *const Reachability,
    ) ZigCodegen {
        return .{
            .allocator = allocator,
            .typed = typed,
            .mvs = mvs,
            .conc = conc,
            .react = react,
            .reach = reach,
        };
    }

    pub fn deinit(self: *ZigCodegen) void {
        self.out.deinit(self.allocator);
        self.fn_bg_vars.deinit(self.allocator);
    }

    pub fn generateLoaded(self: *ZigCodegen, loaded: *const LoadedProgram) ![]const u8 {
        try self.writeLine("const std = @import(\"std\");");
        try self.writeLine("const rt = @import(\"saint_rt.zig\");");
        if (self.reach.uses_net) {
            try self.writeLine("const net = @import(\"saint_net.zig\");");
        }
        if (self.reach.uses_audio) {
            try self.writeLine("const audio = @import(\"saint_audio.zig\");");
        }
        if (self.reach.uses_ui) {
            try self.writeLine("const ui = @import(\"saint_ui.zig\");");
        }
        try self.writeLine("");

        // Emit only DCE-reachable extern "C" function declarations.
        var ext_it = self.typed.registry.extern_fns.iterator();
        while (ext_it.next()) |entry| {
            const ef = entry.value_ptr.*;
            if (!self.reach.isExternReachable(ef.name)) continue;
            try self.writeFmt("extern \"c\" fn {s}(", .{ef.name});
            for (ef.params, 0..) |p, idx| {
                if (idx > 0) try self.writeRaw(", ");
                try self.writeFmt("{s}: ", .{p.name});
                try self.emitType(p.ty);
            }
            try self.writeRaw(") ");
            try self.emitType(ef.return_type);
            try self.writeRaw(";\n");
        }
        if (self.reach.extern_fns.count() > 0) try self.writeLine("");

        // Emit only DCE-reachable structs, enums, and machines across all modules.
        for (loaded.modules) |*mod| {
            for (mod.program.decls) |*decl| {
                switch (decl.kind) {
                    .struct_decl => |*s| {
                        if (self.typed.registry.struct_by_name.get(s.name)) |sid| {
                            if (self.test_mode or self.reach.isStructReachable(sid)) try self.emitStruct(s);
                        }
                    },
                    .enum_decl => |*e| {
                        if (self.typed.registry.enum_by_name.get(e.name)) |eid| {
                            if (self.test_mode or self.reach.isEnumReachable(eid)) try self.emitEnum(e);
                        }
                    },
                    .machine_decl => |*m| {
                        if (self.typed.registry.machine_by_name.get(m.name)) |mid| {
                            if (self.test_mode or self.reach.isMachineReachable(mid)) try self.emitMachine(m);
                        }
                    },
                    else => {},
                }
            }
        }

        // Emit only DCE-reachable functions (or all functions in test_mode).
        for (loaded.modules) |*mod| {
            for (mod.program.decls) |*decl| {
                if (decl.kind == .fn_decl) {
                    const fname = decl.kind.fn_decl.name;
                    if (self.test_mode or self.reach.isFnReachable(fname)) {
                        try self.emitFn(&decl.kind.fn_decl);
                    }
                }
            }
        }

        if (self.test_mode) {
            try self.emitTestMainEntry(loaded);
        } else {
            try self.emitMainEntry();
        }
        return self.out.items;
    }

    fn emitStruct(self: *ZigCodegen, s: *const ast.StructDecl) !void {
        const sid = self.typed.registry.struct_by_name.get(s.name) orelse return;
        const sdef = self.typed.registry.structs.items[sid];

        try self.writeFmt("const St_{s} = struct {{\n", .{s.name});
        self.indent += 1;

        for (sdef.fields) |f| {
            try self.writeIndent();
            try self.writeFmt("{s}: ", .{f.name});
            try self.emitType(f.ty);
            try self.writeRaw(",\n");
        }

        const struct_ty: Type = .{ .struct_t = sid };
        if (self.typed.registry.hasDefault(&struct_ty)) {
            try self.writeLine("");
            try self.writeFmt("pub fn default() St_{s} {{\n", .{s.name});
            self.indent += 1;
            try self.writeLine("return .{");
            self.indent += 1;
            for (sdef.fields) |f| {
                try self.writeIndent();
                try self.writeFmt(".{s} = ", .{f.name});
                if (f.default_expr) |de| {
                    try self.emitExpr(de, true);
                } else {
                    try self.emitDefaultForType(f.ty);
                }
                try self.writeRaw(",\n");
            }
            self.indent -= 1;
            try self.writeLine("};");
            self.indent -= 1;
            try self.writeLine("}");
        }

        try self.writeLine("");
        try self.writeFmt("pub fn clone(self: St_{s}) St_{s} {{\n", .{ s.name, s.name });
        self.indent += 1;
        try self.writeLine("return .{");
        self.indent += 1;
        for (sdef.fields) |f| {
            try self.writeIndent();
            try self.writeFmt(".{s} = rt.cloneAny(", .{f.name});
            try self.emitType(f.ty);
            try self.writeFmt(", self.{s}),\n", .{f.name});
        }
        self.indent -= 1;
        try self.writeLine("};");
        self.indent -= 1;
        try self.writeLine("}");

        try self.writeLine("");
        try self.writeFmt("pub fn deinit(self: *St_{s}) void {{\n", .{s.name});
        self.indent += 1;
        if (sdef.fields.len == 0) {
            try self.writeLine("_ = self;");
        } else {
            for (sdef.fields) |f| {
                try self.writeIndent();
                try self.writeRaw("rt.deinitAny(");
                try self.emitType(f.ty);
                try self.writeFmt(", &self.{s});\n", .{f.name});
            }
        }
        self.indent -= 1;
        try self.writeLine("}");

        // Generate zero-overhead Args::parse() if struct has @cli(...)!
        if (sdef.cli_attr) |cli_attr| {
            try self.emitCliParseMethod(s.name, sdef, cli_attr);
        }

        self.indent -= 1;
        try self.writeLine("};");
        try self.writeLine("");
    }

    fn emitCliParseMethod(self: *ZigCodegen, struct_name: []const u8, sdef: types_mod.StructDef, cli_attr: ast.Attribute) !void {
        const app_name = cli_attr.getStringArg("name") orelse struct_name;
        const app_ver = cli_attr.getStringArg("version") orelse "0.1.0";

        try self.writeLine("");
        try self.writeFmt("pub fn parse() St_{s} {{\n", .{struct_name});
        self.indent += 1;
        try self.writeFmt("var out: St_{s} = St_{s}.default();\n", .{ struct_name, struct_name });
        try self.writeLine("var pos_idx: usize = 0;");
        try self.writeLine("var i: usize = 1;");
        try self.writeLine("while (i < rt.rt_args.len) : (i += 1) {");
        self.indent += 1;
        try self.writeLine("const arg = rt.rt_args[i];");

        // --help / -h
        try self.writeLine("if (std.mem.eql(u8, arg, \"--help\") or std.mem.eql(u8, arg, \"-h\")) {");
        self.indent += 1;
        try self.writeIndent();
        try self.writeFmt("rt.print(rt.SaintString.fromLiteral(\"{s} {s}\\nOptions:\\n  -h, --help  Show help\\n  -V, --version  Show version\"));\n", .{ app_name, app_ver });
        try self.writeLine("std.process.exit(0);");
        self.indent -= 1;
        try self.writeLine("}");

        // --version / -V
        try self.writeLine("if (std.mem.eql(u8, arg, \"--version\") or std.mem.eql(u8, arg, \"-V\")) {");
        self.indent += 1;
        try self.writeIndent();
        try self.writeFmt("rt.print(rt.SaintString.fromLiteral(\"{s} {s}\"));\n", .{ app_name, app_ver });
        try self.writeLine("std.process.exit(0);");
        self.indent -= 1;
        try self.writeLine("}");

        // Named flags (--long / -s)
        for (sdef.fields) |f| {
            const attr = f.arg_attr orelse continue;
            if (attr.hasFlag("positional")) continue;
            const long_name = attr.getStringArg("long") orelse f.name;
            const short_ch = attr.getCharArg("short");

            try self.writeIndent();
            if (short_ch) |sc| {
                try self.writeFmt("if (std.mem.eql(u8, arg, \"--{s}\") or std.mem.eql(u8, arg, \"-{c}\")) {{\n", .{ long_name, sc });
            } else {
                try self.writeFmt("if (std.mem.eql(u8, arg, \"--{s}\")) {{\n", .{long_name});
            }
            self.indent += 1;
            if (f.ty.* == .bool_t) {
                try self.writeIndent();
                try self.writeFmt("out.{s} = true;\n", .{f.name});
                try self.writeLine("continue;");
            } else {
                try self.writeLine("if (i + 1 < rt.rt_args.len) {");
                self.indent += 1;
                try self.writeLine("i += 1;");
                try self.writeLine("const v = rt.rt_args[i];");
                try self.emitCliFieldAssign(f.name, f.ty);
                self.indent -= 1;
                try self.writeLine("}");
                try self.writeLine("continue;");
            }
            self.indent -= 1;
            try self.writeLine("}");
        }

        // Positional args
        var pos_count: usize = 0;
        for (sdef.fields) |f| {
            const attr = f.arg_attr orelse continue;
            if (!attr.hasFlag("positional")) continue;
            try self.writeIndent();
            try self.writeFmt("if (pos_idx == {d}) {{\n", .{pos_count});
            self.indent += 1;
            try self.writeLine("const v = arg;");
            try self.emitCliFieldAssign(f.name, f.ty);
            try self.writeLine("pos_idx += 1;");
            try self.writeLine("continue;");
            self.indent -= 1;
            try self.writeLine("}");
            pos_count += 1;
        }
        try self.writeLine("_ = &pos_idx;");

        self.indent -= 1;
        try self.writeLine("}");
        try self.writeLine("return out;");
        self.indent -= 1;
        try self.writeLine("}");
    }

    fn emitCliFieldAssign(self: *ZigCodegen, field_name: []const u8, ty: *const Type) !void {
        if (ty.* == .string_t) {
            try self.writeIndent();
            try self.writeFmt("out.{s}.deinit();\n", .{field_name});
            try self.writeIndent();
            try self.writeFmt("out.{s} = rt.SaintString.fromLiteral(v).clone();\n", .{field_name});
        } else if (ty.isInt()) {
            try self.writeIndent();
            try self.writeFmt("out.{s} = std.fmt.parseInt(i64, v, 10) catch 0;\n", .{field_name});
        } else if (ty.* == .bool_t) {
            try self.writeIndent();
            try self.writeFmt("out.{s} = std.mem.eql(u8, v, \"true\");\n", .{field_name});
        }
    }

    fn emitEnum(self: *ZigCodegen, e: *const ast.EnumDecl) !void {
        const eid = self.typed.registry.enum_by_name.get(e.name) orelse return;
        const edef = self.typed.registry.enums.items[eid];
        try self.emitTaggedUnion(e.name, edef.variants, edef.default_variant);
    }

    fn emitMachine(self: *ZigCodegen, m: *const ast.MachineDecl) !void {
        const mid = self.typed.registry.machine_by_name.get(m.name) orelse return;
        const mdef = self.typed.registry.machines.items[mid];
        try self.emitTaggedUnion(m.name, mdef.states, null);
    }

    fn emitTaggedUnion(
        self: *ZigCodegen,
        name: []const u8,
        variants: []const types_mod.EnumVariantDef,
        default_variant: ?usize,
    ) !void {
        try self.writeFmt("const St_{s} = union(enum) {{\n", .{name});
        self.indent += 1;

        for (variants) |v| {
            try self.writeIndent();
            try self.writeFmt("v_{s}: ", .{v.name});
            if (v.payload_types.len == 0) {
                try self.writeRaw("void,\n");
            } else if (v.payload_field_names.len > 0) {
                try self.writeRaw("struct { ");
                for (v.payload_field_names, v.payload_types, 0..) |fnm, pt, idx| {
                    if (idx > 0) try self.writeRaw(", ");
                    try self.writeFmt("{s}: ", .{fnm});
                    try self.emitType(pt);
                }
                try self.writeRaw(" },\n");
            } else if (v.payload_types.len == 1) {
                try self.emitType(v.payload_types[0]);
                try self.writeRaw(",\n");
            } else {
                try self.writeRaw("struct { ");
                for (v.payload_types, 0..) |pt, idx| {
                    if (idx > 0) try self.writeRaw(", ");
                    try self.emitType(pt);
                }
                try self.writeRaw(" },\n");
            }
        }

        if (default_variant) |dv| {
            const v = variants[dv];
            try self.writeLine("");
            try self.writeFmt("pub fn default() St_{s} {{\n", .{name});
            self.indent += 1;
            if (v.payload_types.len == 0) {
                try self.writeFmt("return .v_{s};\n", .{v.name});
            } else if (v.payload_types.len == 1) {
                try self.writeIndent();
                try self.writeFmt("return .{{ .v_{s} = ", .{v.name});
                try self.emitDefaultForType(v.payload_types[0]);
                try self.writeRaw(" };\n");
            } else {
                try self.writeIndent();
                try self.writeFmt("return .{{ .v_{s} = .{{ ", .{v.name});
                for (v.payload_types, 0..) |pt, idx| {
                    if (idx > 0) try self.writeRaw(", ");
                    try self.emitDefaultForType(pt);
                }
                try self.writeRaw(" } };\n");
            }
            self.indent -= 1;
            try self.writeLine("}");
        }

        // clone()
        try self.writeLine("");
        try self.writeFmt("pub fn clone(self: St_{s}) St_{s} {{\n", .{ name, name });
        self.indent += 1;
        try self.writeLine("return switch (self) {");
        self.indent += 1;
        for (variants) |v| {
            try self.writeIndent();
            if (v.payload_types.len == 0) {
                try self.writeFmt(".v_{s} => .v_{s},\n", .{ v.name, v.name });
            } else if (v.payload_field_names.len > 0) {
                try self.writeFmt(".v_{s} => |p| .{{ .v_{s} = .{{ ", .{ v.name, v.name });
                for (v.payload_field_names, v.payload_types, 0..) |fnm, pt, idx| {
                    if (idx > 0) try self.writeRaw(", ");
                    try self.writeFmt(".{s} = rt.cloneAny(", .{fnm});
                    try self.emitType(pt);
                    try self.writeFmt(", p.{s})", .{fnm});
                }
                try self.writeRaw(" } },\n");
            } else if (v.payload_types.len == 1) {
                try self.writeFmt(".v_{s} => |p| .{{ .v_{s} = rt.cloneAny(", .{ v.name, v.name });
                try self.emitType(v.payload_types[0]);
                try self.writeRaw(", p) },\n");
            } else {
                try self.writeFmt(".v_{s} => |p| .{{ .v_{s} = .{{ ", .{ v.name, v.name });
                for (v.payload_types, 0..) |pt, idx| {
                    if (idx > 0) try self.writeRaw(", ");
                    try self.writeRaw("rt.cloneAny(");
                    try self.emitType(pt);
                    try self.writeFmt(", p[{d}])", .{idx});
                }
                try self.writeRaw(" } },\n");
            }
        }
        self.indent -= 1;
        try self.writeLine("};");
        self.indent -= 1;
        try self.writeLine("}");

        // deinit()
        try self.writeLine("");
        try self.writeFmt("pub fn deinit(self: *St_{s}) void {{\n", .{name});
        self.indent += 1;
        try self.writeLine("switch (self.*) {");
        self.indent += 1;
        for (variants) |v| {
            try self.writeIndent();
            if (v.payload_types.len == 0) {
                try self.writeFmt(".v_{s} => {{}},\n", .{v.name});
            } else if (v.payload_field_names.len > 0) {
                try self.writeFmt(".v_{s} => |*p| {{ ", .{v.name});
                for (v.payload_field_names, v.payload_types) |fnm, pt| {
                    try self.writeRaw("rt.deinitAny(");
                    try self.emitType(pt);
                    try self.writeFmt(", &p.{s}); ", .{fnm});
                }
                try self.writeRaw("},\n");
            } else if (v.payload_types.len == 1) {
                try self.writeFmt(".v_{s} => |*p| rt.deinitAny(", .{v.name});
                try self.emitType(v.payload_types[0]);
                try self.writeRaw(", p),\n");
            } else {
                try self.writeFmt(".v_{s} => |*p| {{ ", .{v.name});
                for (v.payload_types, 0..) |pt, idx| {
                    try self.writeRaw("rt.deinitAny(");
                    try self.emitType(pt);
                    try self.writeFmt(", &p[{d}]); ", .{idx});
                }
                try self.writeRaw("},\n");
            }
        }
        self.indent -= 1;
        try self.writeLine("}");
        self.indent -= 1;
        try self.writeLine("}");

        self.indent -= 1;
        try self.writeLine("};");
        try self.writeLine("");
    }

    fn emitFn(self: *ZigCodegen, f: *const ast.FnDecl) !void {
        const fn_def = self.typed.registry.fns.get(f.name) orelse return;
        const zig_name = if (std.mem.eql(u8, f.name, "main")) "saint_main" else f.name;
        self.fn_bg_vars.clearRetainingCapacity();

        if (fn_def.is_export_c) {
            try self.writeFmt("export fn {s}(", .{zig_name});
        } else {
            try self.writeFmt("fn {s}(", .{zig_name});
        }
        for (f.params, fn_def.params, 0..) |*p_ast, p_def, idx| {
            if (idx > 0) try self.writeRaw(", ");
            const vinfo = self.typed.param_vars.get(p_ast).?;
            if (p_def.mode == .move) {
                try self.writeFmt("_in_v_{d}: ", .{vinfo.id});
            } else {
                try self.writeFmt("v_{d}: ", .{vinfo.id});
            }
            switch (p_def.mode) {
                .let => {
                    if (p_def.ty.isPrimitive()) {
                        try self.emitType(p_def.ty);
                    } else {
                        try self.writeRaw("*const ");
                        try self.emitType(p_def.ty);
                    }
                },
                .inout => {
                    try self.writeRaw("*");
                    try self.emitType(p_def.ty);
                },
                .move => try self.emitType(p_def.ty),
            }
        }
        if (fn_def.is_export_c) {
            try self.writeRaw(") callconv(.c) ");
        } else {
            try self.writeRaw(") ");
        }
        try self.emitType(fn_def.return_type);
        try self.writeRaw(" {\n");
        self.indent += 1;

        for (f.params, fn_def.params) |*p_ast, p_def| {
            const vinfo = self.typed.param_vars.get(p_ast).?;
            if (p_def.mode == .move) {
                try self.writeIndent();
                try self.writeFmt("var v_{d} = _in_v_{d};\n", .{ vinfo.id, vinfo.id });
                if (self.typed.registry.isHeapBacked(p_def.ty)) {
                    if (self.mvs.ever_moved_vars.contains(vinfo.id)) {
                        try self.writeIndent();
                        try self.writeFmt("var v_{d}_moved: bool = false;\n", .{vinfo.id});
                        try self.writeIndent();
                        try self.writeFmt("defer if (!v_{d}_moved) rt.deinitAny(", .{vinfo.id});
                        try self.emitType(p_def.ty);
                        try self.writeFmt(", &v_{d});\n", .{vinfo.id});
                    } else {
                        try self.writeIndent();
                        try self.writeRaw("defer rt.deinitAny(");
                        try self.emitType(p_def.ty);
                        try self.writeFmt(", &v_{d});\n", .{vinfo.id});
                    }
                }
            } else {
                try self.writeIndent();
                try self.writeFmt("_ = &v_{d};\n", .{vinfo.id});
            }
        }

        // Emit `requires(...)` runtime guards.
        for (f.requires_clauses) |req| {
            try self.writeIndent();
            try self.writeRaw("if (!(");
            try self.emitExpr(req, false);
            try self.writeRaw(")) @panic(\"SaintLang requires(...) contract failed!\");\n");
        }

        for (f.body.stmts) |stmt| {
            try self.emitStmt(stmt);
        }

        self.indent -= 1;
        try self.writeLine("}");
        try self.writeLine("");
    }

    fn emitMainEntry(self: *ZigCodegen) !void {
        const main_def = self.typed.registry.fns.get("main") orelse return;
        try self.writeLine("pub fn main(init: std.process.Init) !void {");
        self.indent += 1;
        try self.writeLine("rt.initRuntimeWithArgs(init);");
        try self.writeLine("defer rt.deinitRuntime();");
        if (self.reach.uses_bg_runtime) {
            try self.writeLine("rt.initBgRuntime();");
            try self.writeLine("defer rt.deinitBgRuntime();");
        }
        switch (main_def.return_type.*) {
            .void_t => try self.writeLine("saint_main();"),
            .result_t => |r| {
                try self.writeLine("var res = saint_main();");
                try self.writeLine("switch (res) {");
                self.indent += 1;
                try self.writeLine(".ok => |*v| { rt.deinitAny(@TypeOf(v.*), v); },");
                if (r.err.* == .string_t) {
                    try self.writeLine(".err => |*e| { defer e.deinit(); rt.printErr(e.*); std.process.exit(1); },");
                } else {
                    try self.writeLine(".err => |*e| { defer rt.deinitAny(@TypeOf(e.*), e); std.process.exit(1); },");
                }
                self.indent -= 1;
                try self.writeLine("}");
            },
            else => {
                try self.writeLine("var res = saint_main();");
                try self.writeLine("rt.deinitAny(@TypeOf(res), &res);");
            },
        }
        self.indent -= 1;
        try self.writeLine("}");
    }

    fn emitTestMainEntry(self: *ZigCodegen, loaded: *const LoadedProgram) !void {
        var test_fns: std.ArrayList([]const u8) = .empty;
        defer test_fns.deinit(self.allocator);
        for (loaded.modules) |*mod| {
            for (mod.program.decls) |*decl| {
                if (decl.kind == .fn_decl) {
                    if (self.typed.registry.fns.get(decl.kind.fn_decl.name)) |fdef| {
                        if (fdef.is_test) try test_fns.append(self.allocator, fdef.name);
                    }
                }
            }
        }

        try self.writeLine("pub fn main(init: std.process.Init) !void {");
        self.indent += 1;
        try self.writeLine("rt.initRuntimeWithArgs(init);");
        try self.writeLine("defer rt.deinitRuntime();");
        if (self.reach.uses_bg_runtime) {
            try self.writeLine("rt.initBgRuntime();");
            try self.writeLine("defer rt.deinitBgRuntime();");
        }
        if (test_fns.items.len == 0) {
            try self.writeLine("rt.print(rt.SaintString.fromLiteral(\"0 tests found.\"));");
        } else {
            try self.writeFmt("var threads: [{d}]std.Thread = undefined;\n", .{test_fns.items.len});
            for (test_fns.items, 0..) |tname, idx| {
                try self.writeIndent();
                try self.writeFmt("threads[{d}] = std.Thread.spawn(.{{}}, {s}, .{{}}) catch @panic(\"test spawn failed\");\n", .{ idx, tname });
            }
            try self.writeLine("for (threads) |t| t.join();");
            try self.writeIndent();
            try self.writeFmt("rt.print(rt.SaintString.fromLiteral(\"PASS: {d}/{d} @test functions passed in parallel.\"));\n", .{ test_fns.items.len, test_fns.items.len });
        }
        self.indent -= 1;
        try self.writeLine("}");
    }

    fn emitStmt(self: *ZigCodegen, stmt: *const ast.Stmt) anyerror!void {
        switch (stmt.kind) {
            .comptime_assert => {}, // Verified statically at compile time.
            .var_decl => |vd| {
                const vinfo = self.typed.var_decls.get(stmt).?;
                const is_heap = self.typed.registry.isHeapBacked(vinfo.ty);
                const lock_info = self.conc.getLock(vinfo.id);
                const is_bg_var = self.typed.bg_bound_vars.contains(vinfo.id);

                // Emit bg slot if this variable is bg-bound.
                if (is_bg_var) {
                    const inner_t = self.typed.bg_bound_vars.get(vinfo.id).?;
                    try self.fn_bg_vars.append(self.allocator, vinfo.id);
                    try self.writeIndent();
                    try self.writeFmt("var v_{d}_slot: rt.BgSlot(", .{vinfo.id});
                    try self.emitType(inner_t);
                    try self.writeRaw(") = .{};\n");
                    try self.writeIndent();
                    try self.writeFmt("defer v_{d}_slot.deinit();\n", .{vinfo.id});
                }

                // Emit dirty flag if tracked by reactivity.
                if (self.react.tracked_vars.contains(vinfo.id)) {
                    try self.writeIndent();
                    try self.writeFmt("var v_{d}_dirty: bool = {s}; _ = &v_{d}_dirty;\n", .{
                        vinfo.id,
                        if (vd.init.kind == .bg_expr) "false" else "true",
                        vinfo.id,
                    });
                }

                // Emit variable declaration (wrapped in auto-lock if inferred by concurrency.zig).
                try self.writeIndent();
                if (lock_info) |li| {
                    switch (li.kind) {
                        .atomic => {
                            try self.writeFmt("var v_{d} = rt.SaintAtomic(", .{vinfo.id});
                            try self.emitType(vinfo.ty);
                            try self.writeRaw(").init(");
                            try self.emitExpr(vd.init, true);
                            try self.writeRaw(");\n");
                            try self.writeIndent();
                            try self.writeFmt("_ = &v_{d};\n", .{vinfo.id});
                            return;
                        },
                        .mutex => {
                            try self.writeFmt("var v_{d} = rt.SaintMutex(", .{vinfo.id});
                            try self.emitType(vinfo.ty);
                            try self.writeRaw(").init(");
                            try self.emitExpr(vd.init, true);
                            try self.writeRaw(");\n");
                            try self.writeIndent();
                            try self.writeFmt("defer v_{d}.deinit();\n", .{vinfo.id});
                            return;
                        },
                        .rwlock => {
                            try self.writeFmt("var v_{d} = rt.SaintRwLock(", .{vinfo.id});
                            try self.emitType(vinfo.ty);
                            try self.writeRaw(").init(");
                            try self.emitExpr(vd.init, true);
                            try self.writeRaw(");\n");
                            try self.writeIndent();
                            try self.writeFmt("defer v_{d}.deinit();\n", .{vinfo.id});
                            return;
                        },
                        .none => {},
                    }
                }

                if (vinfo.is_mut or is_heap or is_bg_var) {
                    try self.writeFmt("var v_{d}: ", .{vinfo.id});
                } else {
                    try self.writeFmt("const v_{d}: ", .{vinfo.id});
                }
                try self.emitType(vinfo.ty);
                try self.writeRaw(" = ");
                if (vd.init.kind == .bg_expr) {
                    try self.writeRaw(".none");
                } else {
                    try self.emitExpr(vd.init, true);
                }
                try self.writeRaw(";\n");

                try self.writeIndent();
                try self.writeFmt("_ = &v_{d};\n", .{vinfo.id});

                if (is_heap and !self.mvs.scratch_vars.contains(vinfo.id)) {
                    if (self.mvs.ever_moved_vars.contains(vinfo.id)) {
                        try self.writeIndent();
                        try self.writeFmt("var v_{d}_moved: bool = false;\n", .{vinfo.id});
                        try self.writeIndent();
                        try self.writeFmt("defer if (!v_{d}_moved) rt.deinitAny(", .{vinfo.id});
                        try self.emitType(vinfo.ty);
                        try self.writeFmt(", &v_{d});\n", .{vinfo.id});
                    } else {
                        try self.writeIndent();
                        try self.writeRaw("defer rt.deinitAny(");
                        try self.emitType(vinfo.ty);
                        try self.writeFmt(", &v_{d});\n", .{vinfo.id});
                    }
                }

                // Dispatch background task if initialized with `bg expr`.
                if (vd.init.kind == .bg_expr) {
                    try self.emitBgDispatch(vinfo.id, vd.init.kind.bg_expr);
                }
            },
            .return_stmt => |rs| {
                try self.writeIndent();
                if (rs.value) |val| {
                    try self.writeRaw("return ");
                    try self.emitExpr(val, true);
                    try self.writeRaw(";\n");
                } else {
                    try self.writeRaw("return;\n");
                }
            },
            .if_stmt => |ifs| {
                try self.writeIndent();
                try self.writeRaw("if (");
                try self.emitExpr(ifs.cond, false);
                try self.writeRaw(") {\n");
                self.indent += 1;
                for (ifs.then_block.stmts) |s| try self.emitStmt(s);
                self.indent -= 1;
                if (ifs.else_branch) |eb| {
                    try self.writeIndent();
                    try self.writeRaw("} else ");
                    switch (eb) {
                        .block => |*b| {
                            try self.writeRaw("{\n");
                            self.indent += 1;
                            for (b.stmts) |s| try self.emitStmt(s);
                            self.indent -= 1;
                            try self.writeLine("}");
                        },
                        .else_if => |elif| try self.emitStmtInline(elif),
                    }
                } else {
                    try self.writeLine("}");
                }
            },
            .while_stmt => |ws| {
                try self.writeIndent();
                try self.writeRaw("while (");
                try self.emitExpr(ws.cond, false);
                try self.writeRaw(") {\n");
                self.indent += 1;
                for (ws.body.stmts) |s| try self.emitStmt(s);
                self.indent -= 1;
                try self.writeLine("}");
            },
            .for_stmt => |fs| {
                const vinfo = self.typed.var_decls.get(stmt).?;
                try self.writeIndent();
                try self.writeRaw("for (");
                try self.emitExpr(fs.iterable, false);
                if (fs.is_inout) {
                    try self.writeFmt(".slice()) |*v_{d}| {{\n", .{vinfo.id});
                } else {
                    try self.writeFmt(".constSlice()) |v_{d}| {{\n", .{vinfo.id});
                }
                self.indent += 1;
                try self.writeIndent();
                try self.writeFmt("_ = &v_{d};\n", .{vinfo.id});
                for (fs.body.stmts) |s| try self.emitStmt(s);
                self.indent -= 1;
                try self.writeLine("}");
            },
            .parallel_for => |fs| {
                try self.emitParallelFor(stmt, &fs);
            },
            .parallel_block => |*blk| {
                try self.emitParallelBlock(stmt, blk);
            },
            .sync_stmt => |sk| {
                try self.emitSyncStmt(sk);
            },
            .react_block => |*blk| {
                try self.emitReactBlock(stmt, blk);
            },
            .unsafe_block => |*blk| {
                for (blk.stmts) |s| try self.emitStmt(s);
            },
            .window_block => |*wb| {
                try self.writeIndent();
                try self.writeRaw("ui.beginWindow(");
                try self.emitExpr(wb.title, false);
                try self.writeRaw(", ");
                try self.emitExpr(wb.width, false);
                try self.writeRaw(", ");
                try self.emitExpr(wb.height, false);
                try self.writeRaw(");\n");
                try self.writeLine("defer ui.endWindow();");
                for (wb.body.stmts) |s| try self.emitStmt(s);
            },
            .view_block => |*blk| {
                try self.writeLine("ui.beginViewFrame();");
                try self.emitReactBlock(stmt, blk);
                try self.writeLine("ui.endViewFrame();");
            },
            .a11y_block => |*ab| {
                const role = ab.attr.getStringArg("role") orelse "custom";
                const lbl = ab.attr.getStringArg("label") orelse "";
                try self.writeIndent();
                try self.writeRaw("ui.emitA11yCustom(rt.SaintString.fromLiteral(");
                try self.emitZigString(role);
                try self.writeRaw("), rt.SaintString.fromLiteral(");
                try self.emitZigString(lbl);
                try self.writeRaw("));\n");
                for (ab.body.stmts) |s| try self.emitStmt(s);
            },
            .match_stmt => |ms| {
                try self.emitMatchStmt(&ms);
            },
            .assign_stmt => |as| {
                // Handle `x = bg expr` assignment.
                if (as.value.kind == .bg_expr and as.target.kind == .path) {
                    if (self.typed.ident_refs.get(as.target)) |vi| {
                        try self.emitBgDispatch(vi.id, as.value.kind.bg_expr);
                        return;
                    }
                }

                // Handle auto-atomic variable assignment / compound assignment.
                if (as.target.kind == .path) {
                    if (self.typed.ident_refs.get(as.target)) |vi| {
                        if (self.conc.getLock(vi.id)) |li| {
                            if (li.kind == .atomic) {
                                try self.writeIndent();
                                if (as.op == .add_assign) {
                                    try self.writeRaw("_ = ");
                                    try self.emitVarPrefix(vi.id);
                                    try self.writeRaw(".fetch_add(");
                                    try self.emitExpr(as.value, false);
                                    try self.writeRaw(");\n");
                                } else if (as.op == .sub_assign) {
                                    try self.writeRaw("_ = ");
                                    try self.emitVarPrefix(vi.id);
                                    try self.writeRaw(".fetch_add(-(");
                                    try self.emitExpr(as.value, false);
                                    try self.writeRaw("));\n");
                                } else {
                                    try self.emitVarPrefix(vi.id);
                                    try self.writeRaw(".store(");
                                    try self.emitExpr(as.value, false);
                                    try self.writeRaw(");\n");
                                }
                                return;
                            }
                        }
                    }
                }

                const target_ty = self.typed.getExprType(as.target);
                const is_heap = self.typed.registry.isHeapBacked(target_ty);

                if (as.op == .assign and is_heap) {
                    const tmp = self.nextTmp();
                    try self.writeIndent();
                    try self.writeFmt("{{ const __rhs_{d} = ", .{tmp});
                    try self.emitExpr(as.value, true);
                    try self.writeRaw("; ");

                    if (as.target.kind == .path) {
                        if (self.typed.ident_refs.get(as.target)) |vi| {
                            if (self.mvs.ever_moved_vars.contains(vi.id)) {
                                try self.writeFmt("if (!v_{d}_moved) rt.deinitAny(", .{vi.id});
                                try self.emitType(target_ty);
                                try self.writeFmt(", &v_{d}); ", .{vi.id});
                            } else {
                                try self.writeRaw("rt.deinitAny(");
                                try self.emitType(target_ty);
                                try self.writeRaw(", ");
                                try self.emitLvaluePtr(as.target);
                                try self.writeRaw("); ");
                            }
                            try self.emitLvalue(as.target);
                            try self.writeFmt(" = __rhs_{d}; ", .{tmp});
                            if (self.mvs.ever_moved_vars.contains(vi.id)) {
                                try self.writeFmt("v_{d}_moved = false; ", .{vi.id});
                            }
                            if (self.react.tracked_vars.contains(vi.id)) {
                                try self.writeFmt("v_{d}_dirty = true; ", .{vi.id});
                            }
                            try self.writeRaw("}\n");
                            return;
                        }
                    }

                    try self.writeRaw("rt.deinitAny(");
                    try self.emitType(target_ty);
                    try self.writeRaw(", ");
                    try self.emitLvaluePtr(as.target);
                    try self.writeRaw("); ");
                    try self.emitLvalue(as.target);
                    try self.writeFmt(" = __rhs_{d}; }}\n", .{tmp});
                    return;
                }

                try self.writeIndent();
                try self.emitLvalue(as.target);
                const op_str = switch (as.op) {
                    .assign => " = ",
                    .add_assign => " += ",
                    .sub_assign => " -= ",
                    .mul_assign => " *= ",
                    .div_assign => " /= ",
                };
                try self.writeRaw(op_str);
                try self.emitExpr(as.value, true);
                try self.writeRaw(";\n");

                if (as.target.kind == .path) {
                    if (self.typed.ident_refs.get(as.target)) |vi| {
                        if (self.react.tracked_vars.contains(vi.id)) {
                            try self.writeIndent();
                            try self.writeFmt("v_{d}_dirty = true;\n", .{vi.id});
                        }
                    }
                }
            },
            .expr_stmt => |e| {
                const ety = self.typed.getExprType(e);
                try self.writeIndent();
                if (ety.* == .void_t) {
                    try self.emitExpr(e, false);
                    if (self.out.items.len > 0 and self.out.items[self.out.items.len - 1] == '}') {
                        try self.writeRaw("\n");
                    } else {
                        try self.writeRaw(";\n");
                    }
                } else if (self.typed.registry.isHeapBacked(ety) and !self.isBorrowedPlace(e)) {
                    const tmp = self.nextTmp();
                    try self.writeFmt("{{ var __disc_{d} = ", .{tmp});
                    try self.emitExpr(e, true);
                    try self.writeFmt("; rt.deinitAny(@TypeOf(__disc_{d}), &__disc_{d}); }}\n", .{ tmp, tmp });
                } else {
                    try self.writeRaw("_ = ");
                    try self.emitExpr(e, false);
                    try self.writeRaw(";\n");
                }
            },
        }
    }

    // -------------------------------------------------------------------------
    // Structured Parallelism Lowering (`parallel` & `parallel for`)
    // -------------------------------------------------------------------------

    fn emitParallelFor(self: *ZigCodegen, stmt: *const ast.Stmt, fs: *const ast.Stmt.ForStmt) !void {
        const region = self.conc.regions.get(stmt) orelse conc_mod.ParallelRegionInfo{ .captured_vars = &.{}, .ordered_locks = &.{} };
        const loop_vi = self.typed.var_decls.get(stmt).?;
        const elem_ty = loop_vi.ty;
        const tmp = self.nextTmp();

        var cap_set = std.AutoHashMap(VarId, void).init(self.allocator);
        defer cap_set.deinit();
        for (region.captured_vars) |vid| try cap_set.put(vid, {});

        try self.writeLine("{");
        self.indent += 1;

        // Build Ctx struct capturing pointers to outer variables (safe because all threads join before block exit!).
        try self.writeFmt("const __PforCtx_{d} = struct {{\n", .{tmp});
        self.indent += 1;
        if (fs.is_inout) {
            try self.writeIndent();
            try self.writeRaw("slice: []");
            try self.emitType(elem_ty);
            try self.writeRaw(",\n");
        } else {
            try self.writeIndent();
            try self.writeRaw("slice: []const ");
            try self.emitType(elem_ty);
            try self.writeRaw(",\n");
        }
        for (region.captured_vars) |vid| {
            const vi = self.typed.all_vars.get(vid).?;
            try self.writeIndent();
            try self.writeFmt("v_{d}: *", .{vid});
            try self.emitCapturedType(vid, vi.ty);
            try self.writeRaw(",\n");
        }
        self.indent -= 1;
        try self.writeLine("};");

        // Worker function running on a chunk [start..end) of the slice.
        try self.writeFmt("const __pfor_worker_{d} = struct {{\n", .{tmp});
        self.indent += 1;
        try self.writeFmt("fn run(ctx: __PforCtx_{d}, start: usize, end: usize) void {{\n", .{tmp});
        self.indent += 1;
        try self.writeLine("var __i = start;");
        try self.writeLine("while (__i < end) : (__i += 1) {");
        self.indent += 1;
        if (fs.is_inout) {
            try self.writeIndent();
            try self.writeFmt("const v_{d} = &ctx.slice[__i]; _ = &v_{d};\n", .{ loop_vi.id, loop_vi.id });
        } else {
            try self.writeIndent();
            try self.writeFmt("const v_{d} = ctx.slice[__i]; _ = &v_{d};\n", .{ loop_vi.id, loop_vi.id });
        }

        // Acquire auto-locks in deterministic ascending lock_id order!
        for (region.ordered_locks) |lvid| {
            try self.writeIndent();
            try self.writeFmt("ctx.v_{d}.lock();\n", .{lvid});
            try self.writeIndent();
            try self.writeFmt("defer ctx.v_{d}.unlock();\n", .{lvid});
        }

        const prev_ctx = self.parallel_ctx_vars;
        self.parallel_ctx_vars = &cap_set;
        for (fs.body.stmts) |s| try self.emitStmt(s);
        self.parallel_ctx_vars = prev_ctx;

        self.indent -= 1;
        try self.writeLine("}");
        self.indent -= 1;
        try self.writeLine("}");
        self.indent -= 1;
        try self.writeLine("}.run;");

        // Instantiate context and spawn up to 4 threads, joining all before exit.
        try self.writeIndent();
        try self.writeFmt("const __ctx_{d} = __PforCtx_{d}{{ .slice = ", .{ tmp, tmp });
        try self.emitExpr(fs.iterable, false);
        try self.writeRaw(if (fs.is_inout) ".slice()" else ".constSlice()");
        for (region.captured_vars) |vid| {
            try self.writeFmt(", .v_{d} = &v_{d}", .{ vid, vid });
        }
        try self.writeRaw(" };\n");

        try self.writeFmt("const __total_{d} = __ctx_{d}.slice.len;\n", .{ tmp, tmp });
        try self.writeFmt("const __nthreads_{d}: usize = @min(__total_{d}, 4);\n", .{ tmp, tmp });
        try self.writeFmt("if (__nthreads_{d} <= 1) {{\n", .{tmp});
        self.indent += 1;
        try self.writeFmt("__pfor_worker_{d}(__ctx_{d}, 0, __total_{d});\n", .{ tmp, tmp, tmp });
        self.indent -= 1;
        try self.writeLine("} else {");
        self.indent += 1;
        try self.writeFmt("var __threads_{d}: [4]std.Thread = undefined;\n", .{tmp});
        try self.writeFmt("const __chunk_{d} = (__total_{d} + __nthreads_{d} - 1) / __nthreads_{d};\n", .{ tmp, tmp, tmp, tmp });
        try self.writeFmt("var __spawned_{d}: usize = 0;\n", .{tmp});
        try self.writeFmt("var __ti_{d}: usize = 0;\n", .{tmp});
        try self.writeFmt("while (__ti_{d} < __nthreads_{d}) : (__ti_{d} += 1) {{\n", .{ tmp, tmp, tmp });
        self.indent += 1;
        try self.writeFmt("const __s = __ti_{d} * __chunk_{d};\n", .{ tmp, tmp });
        try self.writeFmt("if (__s >= __total_{d}) break;\n", .{tmp});
        try self.writeFmt("const __e = @min(__s + __chunk_{d}, __total_{d});\n", .{ tmp, tmp });
        try self.writeFmt("__threads_{d}[__spawned_{d}] = std.Thread.spawn(.{{}}, __pfor_worker_{d}, .{{ __ctx_{d}, __s, __e }}) catch @panic(\"thread spawn failed\");\n", .{ tmp, tmp, tmp, tmp });
        try self.writeFmt("__spawned_{d} += 1;\n", .{tmp});
        self.indent -= 1;
        try self.writeLine("}");
        try self.writeFmt("for (__threads_{d}[0..__spawned_{d}]) |__t| __t.join();\n", .{ tmp, tmp });
        self.indent -= 1;
        try self.writeLine("}");

        self.indent -= 1;
        try self.writeLine("}");
    }

    fn emitParallelBlock(self: *ZigCodegen, stmt: *const ast.Stmt, blk: *const ast.Block) !void {
        const region = self.conc.regions.get(stmt) orelse conc_mod.ParallelRegionInfo{ .captured_vars = &.{}, .ordered_locks = &.{} };
        const tmp = self.nextTmp();

        var cap_set = std.AutoHashMap(VarId, void).init(self.allocator);
        defer cap_set.deinit();
        for (region.captured_vars) |vid| try cap_set.put(vid, {});

        try self.writeLine("{");
        self.indent += 1;

        try self.writeFmt("const __PblkCtx_{d} = struct {{\n", .{tmp});
        self.indent += 1;
        for (region.captured_vars) |vid| {
            const vi = self.typed.all_vars.get(vid).?;
            try self.writeIndent();
            try self.writeFmt("v_{d}: *", .{vid});
            try self.emitCapturedType(vid, vi.ty);
            try self.writeRaw(",\n");
        }
        self.indent -= 1;
        try self.writeLine("};");

        try self.writeIndent();
        try self.writeFmt("const __ctx_{d} = __PblkCtx_{d}{{ ", .{ tmp, tmp });
        for (region.captured_vars, 0..) |vid, idx| {
            if (idx > 0) try self.writeRaw(", ");
            try self.writeFmt(".v_{d} = &v_{d}", .{ vid, vid });
        }
        try self.writeRaw(" };\n");
        try self.writeFmt("_ = &__ctx_{d};\n", .{tmp});

        try self.writeFmt("var __threads_{d}: [{d}]std.Thread = undefined;\n", .{ tmp, blk.stmts.len });

        const prev_ctx = self.parallel_ctx_vars;
        self.parallel_ctx_vars = &cap_set;
        for (blk.stmts, 0..) |s, sidx| {
            try self.writeFmt("const __pw_{d}_{d} = struct {{ fn run(ctx: __PblkCtx_{d}) void {{\n", .{ tmp, sidx, tmp });
            self.indent += 1;
            try self.writeLine("_ = &ctx;");
            for (region.ordered_locks) |lvid| {
                try self.writeIndent();
                try self.writeFmt("ctx.v_{d}.lock();\n", .{lvid});
                try self.writeIndent();
                try self.writeFmt("defer ctx.v_{d}.unlock();\n", .{lvid});
            }
            try self.emitStmt(s);
            self.indent -= 1;
            try self.writeLine("} }.run;");
            try self.writeFmt("__threads_{d}[{d}] = std.Thread.spawn(.{{}}, __pw_{d}_{d}, .{{__ctx_{d}}}) catch @panic(\"thread spawn failed\");\n", .{ tmp, sidx, tmp, sidx, tmp });
        }
        self.parallel_ctx_vars = prev_ctx;

        try self.writeFmt("for (__threads_{d}) |__t| __t.join();\n", .{tmp});

        self.indent -= 1;
        try self.writeLine("}");
    }

    fn emitCapturedType(self: *ZigCodegen, vid: VarId, ty: *const Type) !void {
        if (self.conc.getLock(vid)) |li| {
            switch (li.kind) {
                .atomic => {
                    try self.writeRaw("rt.SaintAtomic(");
                    try self.emitType(ty);
                    try self.writeRaw(")");
                    return;
                },
                .mutex => {
                    try self.writeRaw("rt.SaintMutex(");
                    try self.emitType(ty);
                    try self.writeRaw(")");
                    return;
                },
                .rwlock => {
                    try self.writeRaw("rt.SaintRwLock(");
                    try self.emitType(ty);
                    try self.writeRaw(")");
                    return;
                },
                .none => {},
            }
        }
        try self.emitType(ty);
    }

    // -------------------------------------------------------------------------
    // Background Tasks (`bg`), `sync` / `sync_wait`, and `react` Lowering
    // -------------------------------------------------------------------------

    fn emitBgDispatch(self: *ZigCodegen, target_vid: VarId, inner_expr: *const ast.Expr) !void {
        const inner_t = self.typed.bg_bound_vars.get(target_vid) orelse self.typed.getExprType(inner_expr);
        const tmp = self.nextTmp();

        try self.writeLine("{");
        self.indent += 1;
        try self.writeLine("rt.bgTaskStart();");
        try self.writeFmt("const __bg_fn_{d} = struct {{\n", .{tmp});
        self.indent += 1;
        try self.writeIndent();
        try self.writeRaw("fn run(slot: *rt.BgSlot(");
        try self.emitType(inner_t);
        try self.writeRaw(")) void {\n");
        self.indent += 1;
        try self.writeIndent();
        try self.writeRaw("const __res = ");
        try self.emitExpr(inner_expr, true);
        try self.writeRaw(";\n");
        try self.writeLine("slot.store(__res);");
        self.indent -= 1;
        try self.writeLine("}");
        self.indent -= 1;
        try self.writeLine("}.run;");
        try self.writeIndent();
        try self.writeFmt("const __bgt_{d} = std.Thread.spawn(.{{}}, __bg_fn_{d}, .{{&v_{d}_slot}}) catch @panic(\"bg spawn failed\");\n", .{ tmp, tmp, target_vid });
        try self.writeIndent();
        try self.writeFmt("rt.bgRegisterThread(__bgt_{d});\n", .{tmp});
        self.indent -= 1;
        try self.writeLine("}");
    }

    fn emitSyncStmt(self: *ZigCodegen, kind: ast.Stmt.SyncKind) !void {
        if (kind == .blocking) {
            try self.writeLine("rt.bgWaitForAny();");
        } else {
            try self.writeLine("rt.bgClearReadyEvents();");
        }
        // Swap all completed bg results into their bound variables and mark dirty!
        for (self.fn_bg_vars.items) |vid| {
            const vinfo = self.typed.all_vars.get(vid).?;
            try self.writeIndent();
            try self.writeFmt("if (v_{d}_slot.takeReady()) |__bg_val| {{\n", .{vid});
            self.indent += 1;
            try self.writeIndent();
            try self.writeRaw("rt.deinitAny(");
            try self.emitType(vinfo.ty);
            try self.writeFmt(", &v_{d});\n", .{vid});
            try self.writeIndent();
            try self.writeFmt("v_{d} = .{{ .some = __bg_val }};\n", .{vid});
            if (self.react.tracked_vars.contains(vid)) {
                try self.writeIndent();
                try self.writeFmt("v_{d}_dirty = true;\n", .{vid});
            }
            self.indent -= 1;
            try self.writeLine("}");
        }
        // O(1) Frame Scratch Arena reset at every `sync`!
        if (self.reach.uses_scratch_arena) {
            try self.writeLine("rt.resetScratchArena();");
        }
    }

    fn emitReactBlock(self: *ZigCodegen, stmt: *const ast.Stmt, blk: *const ast.Block) !void {
        const info = self.react.blocks.get(stmt);
        const prev_react = self.in_react;
        self.in_react = true;
        defer self.in_react = prev_react;

        if (info) |rb| {
            var cleared = std.AutoHashMap(VarId, void).init(self.allocator);
            defer cleared.deinit();

            for (rb.units) |unit| {
                if (unit.deps.len > 0) {
                    try self.writeIndent();
                    try self.writeRaw("if (");
                    for (unit.deps, 0..) |dep_vid, idx| {
                        if (idx > 0) try self.writeRaw(" or ");
                        try self.writeFmt("v_{d}_dirty", .{dep_vid});
                        try cleared.put(dep_vid, {});
                    }
                    try self.writeRaw(") {\n");
                    self.indent += 1;
                    try self.emitStmt(unit.stmt);
                    self.indent -= 1;
                    try self.writeLine("}");
                } else {
                    try self.emitStmt(unit.stmt);
                }
            }

            var cit = cleared.keyIterator();
            while (cit.next()) |vid_ptr| {
                try self.writeIndent();
                try self.writeFmt("v_{d}_dirty = false;\n", .{vid_ptr.*});
            }
        } else {
            for (blk.stmts) |s| try self.emitStmt(s);
        }
    }

    fn emitStmtInline(self: *ZigCodegen, stmt: *const ast.Stmt) anyerror!void {
        const ifs = stmt.kind.if_stmt;
        try self.writeRaw("if (");
        try self.emitExpr(ifs.cond, false);
        try self.writeRaw(") {\n");
        self.indent += 1;
        for (ifs.then_block.stmts) |s| try self.emitStmt(s);
        self.indent -= 1;
        if (ifs.else_branch) |eb| {
            try self.writeIndent();
            try self.writeRaw("} else ");
            switch (eb) {
                .block => |*b| {
                    try self.writeRaw("{\n");
                    self.indent += 1;
                    for (b.stmts) |s| try self.emitStmt(s);
                    self.indent -= 1;
                    try self.writeLine("}");
                },
                .else_if => |elif| try self.emitStmtInline(elif),
            }
        } else {
            try self.writeLine("}");
        }
    }

    fn emitMatchStmt(self: *ZigCodegen, ms: *const ast.Stmt.MatchStmt) !void {
        const scrut_ty = self.typed.getExprType(ms.scrutinee);

        if (scrut_ty.* == .string_t) {
            const tmp = self.nextTmp();
            try self.writeIndent();
            try self.writeFmt("{{ const __scrut_{d} = ", .{tmp});
            try self.emitExpr(ms.scrutinee, false);
            try self.writeRaw(";\n");
            self.indent += 1;
            for (ms.arms, 0..) |*arm, idx| {
                try self.writeIndent();
                if (idx > 0) try self.writeRaw("else ");
                switch (arm.pattern.kind) {
                    .wildcard => try self.writeRaw("{\n"),
                    .string_lit => |s| {
                        try self.writeFmt("if (rt.SaintString.eql(__scrut_{d}, rt.SaintString.fromLiteral(", .{tmp});
                        try self.emitZigString(s);
                        try self.writeRaw("))) {\n");
                    },
                    else => try self.writeRaw("{\n"),
                }
                self.indent += 1;
                try self.emitMatchArmBody(&arm.body);
                self.indent -= 1;
                try self.writeLine("}");
            }
            self.indent -= 1;
            try self.writeLine("}");
            return;
        }

        const scrut_is_temp = self.typed.registry.isHeapBacked(scrut_ty) and !self.isBorrowedPlace(ms.scrutinee);
        if (scrut_is_temp) {
            const mtmp = self.nextTmp();
            try self.writeIndent();
            try self.writeFmt("{{ var __ms_{d} = ", .{mtmp});
            try self.emitExpr(ms.scrutinee, true);
            try self.writeFmt("; defer rt.deinitAny(@TypeOf(__ms_{d}), &__ms_{d});\n", .{ mtmp, mtmp });
            self.indent += 1;
            try self.writeIndent();
            try self.writeFmt("switch (__ms_{d}) {{\n", .{mtmp});
        } else {
            try self.writeIndent();
            try self.writeRaw("switch (");
            try self.emitExpr(ms.scrutinee, false);
            try self.writeRaw(") {\n");
        }
        self.indent += 1;

        for (ms.arms) |*arm| {
            const bindings = self.typed.match_arm_bindings.get(arm) orelse &.{};
            try self.writeIndent();
            switch (arm.pattern.kind) {
                .wildcard => try self.writeRaw("else => "),
                .bool_lit => |b| try self.writeFmt("{s} => ", .{if (b) "true" else "false"}),
                .int_lit => |n| try self.writeFmt("{d} => ", .{n}),
                .char_lit => |c| try self.writeFmt("{d} => ", .{c}),
                .float_lit => |f| try self.writeFmt("{d} => ", .{f}),
                .string_lit => try self.writeRaw("else => "),
                .path => |pp| {
                    const vname = pp.path[pp.path.len - 1];
                    switch (scrut_ty.*) {
                        .option_t => {
                            if (std.mem.eql(u8, vname, "Some")) {
                                try self.writeFmt(".some => |v_{d}| ", .{bindings[0].id});
                            } else {
                                try self.writeRaw(".none => ");
                            }
                        },
                        .result_t => {
                            if (std.mem.eql(u8, vname, "Ok")) {
                                try self.writeFmt(".ok => |v_{d}| ", .{bindings[0].id});
                            } else {
                                try self.writeFmt(".err => |v_{d}| ", .{bindings[0].id});
                            }
                        },
                        .enum_t, .machine_t => {
                            const has_named_fields = blk: {
                                if (scrut_ty.* == .machine_t) {
                                    const mdef = self.typed.registry.machines.items[scrut_ty.machine_t];
                                    if (mdef.findState(vname)) |sidx| {
                                        break :blk mdef.states[sidx].payload_field_names.len > 0;
                                    }
                                }
                                break :blk false;
                            };

                            if (bindings.len == 0) {
                                try self.writeFmt(".v_{s} => ", .{vname});
                            } else if (has_named_fields) {
                                const ptmp = self.nextTmp();
                                try self.writeFmt(".v_{s} => |__p_{d}| {{\n", .{ vname, ptmp });
                                self.indent += 1;
                                for (bindings) |b| {
                                    try self.writeIndent();
                                    try self.writeFmt("const v_{d} = __p_{d}.{s}; _ = &v_{d};\n", .{ b.id, ptmp, b.name, b.id });
                                }
                                try self.emitMatchArmBody(&arm.body);
                                self.indent -= 1;
                                try self.writeLine("},");
                                continue;
                            } else if (bindings.len == 1) {
                                try self.writeFmt(".v_{s} => |v_{d}| ", .{ vname, bindings[0].id });
                            } else {
                                const ptmp = self.nextTmp();
                                try self.writeFmt(".v_{s} => |__p_{d}| {{\n", .{ vname, ptmp });
                                self.indent += 1;
                                for (bindings, 0..) |b, bidx| {
                                    try self.writeIndent();
                                    try self.writeFmt("const v_{d} = __p_{d}[{d}]; _ = &v_{d};\n", .{ b.id, ptmp, bidx, b.id });
                                }
                                try self.emitMatchArmBody(&arm.body);
                                self.indent -= 1;
                                try self.writeLine("},");
                                continue;
                            }
                        },
                        else => try self.writeRaw("else => "),
                    }
                },
            }

            try self.writeRaw("{\n");
            self.indent += 1;
            for (bindings) |b| {
                try self.writeIndent();
                try self.writeFmt("_ = &v_{d};\n", .{b.id});
            }
            try self.emitMatchArmBody(&arm.body);
            self.indent -= 1;
            try self.writeLine("},");
        }

        self.indent -= 1;
        try self.writeLine("}");
        if (scrut_is_temp) {
            self.indent -= 1;
            try self.writeLine("}");
        }
    }

    fn emitMatchArmBody(self: *ZigCodegen, body: *const ast.MatchArm.Body) !void {
        switch (body.*) {
            .expr => |e| {
                const ety = self.typed.getExprType(e);
                try self.writeIndent();
                if (ety.* == .void_t) {
                    try self.emitExpr(e, false);
                    if (self.out.items.len > 0 and self.out.items[self.out.items.len - 1] == '}') {
                        try self.writeRaw("\n");
                    } else {
                        try self.writeRaw(";\n");
                    }
                } else {
                    try self.writeRaw("_ = ");
                    try self.emitExpr(e, false);
                    try self.writeRaw(";\n");
                }
            },
            .block => |*b| {
                for (b.stmts) |s| try self.emitStmt(s);
            },
        }
    }

    fn emitExpr(self: *ZigCodegen, expr: *const ast.Expr, is_owned_dest: bool) anyerror!void {
        if (self.typed.runtime_checks.get(expr)) |rb| {
            try self.writeRaw("rt.checkRange(");
            try self.emitExprRaw(expr, is_owned_dest);
            try self.writeFmt(", {d}, {d})", .{ rb.min, rb.max });
            return;
        }
        try self.emitExprRaw(expr, is_owned_dest);
    }

    fn emitExprRaw(self: *ZigCodegen, expr: *const ast.Expr, is_owned_dest: bool) anyerror!void {
        switch (expr.kind) {
            .int_lit => |n| try self.writeFmt("{d}", .{n}),
            .float_lit => |f| try self.writeFmt("{d}", .{f}),
            .bool_lit => |b| try self.writeRaw(if (b) "true" else "false"),
            .char_lit => |c| try self.writeFmt("{d}", .{c}),
            .string_lit => |s| {
                try self.writeRaw("rt.SaintString.fromLiteral(");
                try self.emitZigString(s);
                try self.writeRaw(")");
            },
            .bg_expr => {
                try self.writeRaw(".none");
            },
            .path => {
                if (self.typed.enum_unit_vals.get(expr)) |ev| {
                    if (ev.enum_id == null and ev.machine_id == null) {
                        try self.writeRaw(".none");
                    } else {
                        try self.writeFmt(".v_{s}", .{ev.variant_name});
                    }
                    return;
                }
                if (self.typed.ident_refs.get(expr)) |vi| {
                    if (self.conc.getLock(vi.id)) |li| {
                        switch (li.kind) {
                            .atomic => {
                                try self.emitVarPrefix(vi.id);
                                try self.writeRaw(".load()");
                                return;
                            },
                            .mutex, .rwlock => {
                                try self.emitVarPrefix(vi.id);
                                try self.writeRaw(".data");
                                return;
                            },
                            .none => {},
                        }
                    }

                    const is_moved_here = self.mvs.moved_exprs.contains(expr);
                    if (is_moved_here and self.mvs.ever_moved_vars.contains(vi.id)) {
                        const t = self.nextTmp();
                        try self.writeFmt("blk_m_{d}: {{ v_{d}_moved = true; break :blk_m_{d} v_{d}; }}", .{ t, vi.id, t, vi.id });
                        return;
                    }
                    if (self.isPtrVar(vi)) {
                        try self.emitVarPrefix(vi.id);
                        try self.writeRaw(".*");
                    } else {
                        try self.emitVarPrefix(vi.id);
                        if (self.parallel_ctx_vars != null and self.parallel_ctx_vars.?.contains(vi.id)) {
                            try self.writeRaw(".*");
                        }
                    }
                }
            },
            .struct_init => |si| {
                // Machine state struct init: `Machine::State { field: val }`
                if (self.typed.machine_inits.get(expr)) |mi| {
                    const mdef = self.typed.registry.machines.items[mi.machine_id.?];
                    const st = mdef.states[mi.variant_index];
                    try self.writeFmt("St_{s}{{ .v_{s} = .{{ ", .{ mdef.name, st.name });
                    for (st.payload_field_names, 0..) |fnm, idx| {
                        if (idx > 0) try self.writeRaw(", ");
                        try self.writeFmt(".{s} = ", .{fnm});
                        for (si.fields) |fi| {
                            if (std.mem.eql(u8, fi.name, fnm)) {
                                try self.emitExpr(fi.value, true);
                                break;
                            }
                        }
                    }
                    try self.writeRaw(" } }");
                    return;
                }

                const sname = si.path[si.path.len - 1];
                const sid = self.typed.registry.struct_by_name.get(sname) orelse return;
                const sdef = self.typed.registry.structs.items[sid];
                try self.writeFmt("St_{s}{{ ", .{sname});
                for (sdef.fields, 0..) |sf, idx| {
                    if (idx > 0) try self.writeRaw(", ");
                    try self.writeFmt(".{s} = ", .{sf.name});
                    var found: ?*const ast.Expr = null;
                    for (si.fields) |fi| {
                        if (std.mem.eql(u8, fi.name, sf.name)) {
                            found = fi.value;
                            break;
                        }
                    }
                    if (found) |fe| {
                        try self.emitExpr(fe, true);
                    } else if (sf.default_expr) |de| {
                        try self.emitExpr(de, true);
                    } else {
                        try self.emitDefaultForType(sf.ty);
                    }
                }
                try self.writeRaw(" }");
            },
            .list_lit => |elems| {
                const list_ty = self.typed.getExprType(expr);
                const elem_ty = list_ty.list_t;
                if (elems.len == 0) {
                    try self.writeRaw("rt.SaintList(");
                    try self.emitType(elem_ty);
                    try self.writeRaw(").init()");
                } else {
                    const tmp = self.nextTmp();
                    try self.writeFmt("blk_l_{d}: {{ var __l_{d} = rt.SaintList(", .{ tmp, tmp });
                    try self.emitType(elem_ty);
                    try self.writeRaw(").init(); ");
                    for (elems) |e| {
                        try self.writeFmt("__l_{d}.push(", .{tmp});
                        try self.emitExpr(e, true);
                        try self.writeRaw("); ");
                    }
                    try self.writeFmt("break :blk_l_{d} __l_{d}; }}", .{ tmp, tmp });
                }
            },
            .field_access => |fa| {
                const field_ty = self.typed.getExprType(expr);
                if (is_owned_dest and self.typed.registry.isHeapBacked(field_ty)) {
                    try self.writeRaw("rt.cloneAny(");
                    try self.emitType(field_ty);
                    try self.writeRaw(", ");
                    try self.emitExpr(fa.object, false);
                    try self.writeFmt(".{s})", .{fa.field});
                } else {
                    try self.emitExpr(fa.object, false);
                    try self.writeFmt(".{s}", .{fa.field});
                }
            },
            .index => |ix| {
                try self.emitExpr(ix.object, false);
                try self.writeRaw(".at(");
                try self.emitExpr(ix.index, false);
                try self.writeRaw(")");
            },
            .try_expr => |inner| {
                const inner_ty = self.typed.getExprType(inner);
                const tmp = self.nextTmp();
                try self.writeFmt("blk_t_{d}: {{ const __r_{d} = ", .{ tmp, tmp });
                try self.emitExpr(inner, true);
                switch (inner_ty.*) {
                    .result_t => try self.writeFmt("; switch (__r_{d}) {{ .ok => |v| break :blk_t_{d} v, .err => |e| return .{{ .err = e }} }} }}", .{ tmp, tmp }),
                    .option_t => try self.writeFmt("; switch (__r_{d}) {{ .some => |v| break :blk_t_{d} v, .none => return .none }} }}", .{ tmp, tmp }),
                    else => try self.writeFmt("; break :blk_t_{d} __r_{d}; }}", .{ tmp, tmp }),
                }
            },
            .unary => |u| {
                switch (u.op) {
                    .neg => {
                        try self.writeRaw("-(");
                        try self.emitExpr(u.operand, false);
                        try self.writeRaw(")");
                    },
                    .not => {
                        try self.writeRaw("!(");
                        try self.emitExpr(u.operand, false);
                        try self.writeRaw(")");
                    },
                    .deref => {
                        try self.writeRaw("(");
                        try self.emitExpr(u.operand, false);
                        try self.writeRaw(")[0]");
                    },
                    .addr_of => {
                        try self.writeRaw("@as([*c]");
                        const op_ty = self.typed.getExprType(u.operand);
                        try self.emitType(op_ty);
                        try self.writeRaw(", @ptrCast(");
                        try self.emitLvaluePtr(u.operand);
                        try self.writeRaw("))");
                    },
                }
            },
            .binary => |b| {
                const lt = self.typed.getExprType(b.left);
                if (b.op == .add and lt.* == .string_t) {
                    const tmp = self.nextTmp();
                    try self.writeFmt("blk_s_{d}: {{ ", .{tmp});
                    const l_temp = !self.isBorrowedPlace(b.left);
                    const r_temp = !self.isBorrowedPlace(b.right);
                    try self.writeFmt("{s} __sl_{d} = ", .{ if (l_temp) "var" else "const", tmp });
                    try self.emitExpr(b.left, l_temp);
                    if (l_temp) try self.writeFmt("; defer __sl_{d}.deinit()", .{tmp});
                    try self.writeFmt("; {s} __sr_{d} = ", .{ if (r_temp) "var" else "const", tmp });
                    try self.emitExpr(b.right, r_temp);
                    if (r_temp) try self.writeFmt("; defer __sr_{d}.deinit()", .{tmp});
                    const concat_fn = if (self.in_react) "rt.SaintString.concatScratch" else "rt.SaintString.concat";
                    try self.writeFmt("; break :blk_s_{d} {s}(__sl_{d}, __sr_{d}); }}", .{ tmp, concat_fn, tmp, tmp });
                    return;
                }
                if ((b.op == .eq or b.op == .neq) and lt.* == .string_t) {
                    if (b.op == .neq) try self.writeRaw("!");
                    try self.writeRaw("rt.SaintString.eql(");
                    try self.emitExpr(b.left, false);
                    try self.writeRaw(", ");
                    try self.emitExpr(b.right, false);
                    try self.writeRaw(")");
                    return;
                }
                if ((b.op == .eq or b.op == .neq) and lt.* == .handle_t) {
                    if (b.op == .neq) try self.writeRaw("!");
                    try self.writeRaw("rt.SaintHandle.eql(");
                    try self.emitExpr(b.left, false);
                    try self.writeRaw(", ");
                    try self.emitExpr(b.right, false);
                    try self.writeRaw(")");
                    return;
                }
                try self.writeRaw("(");
                try self.emitExpr(b.left, false);
                const op_s = switch (b.op) {
                    .add => " + ",
                    .sub => " - ",
                    .mul => " * ",
                    .div => " / ",
                    .mod => " % ",
                    .lt => " < ",
                    .lt_eq => " <= ",
                    .gt => " > ",
                    .gt_eq => " >= ",
                    .eq => " == ",
                    .neq => " != ",
                    .and_op => " and ",
                    .or_op => " or ",
                };
                try self.writeRaw(op_s);
                try self.emitExpr(b.right, false);
                try self.writeRaw(")");
            },
            .call => |c| try self.emitCall(expr, c.callee, c.args),
        }
    }

    fn emitCall(self: *ZigCodegen, call_expr: *const ast.Expr, callee: *const ast.Expr, args: []const ast.CallArg) !void {
        const target = self.typed.call_targets.get(call_expr) orelse return;
        switch (target) {
            .builtin_print => {
                if (args.len == 0) {
                    try self.writeRaw("rt.print(rt.SaintString.fromLiteral(\"\"))");
                } else {
                    const arg_ty = self.typed.getExprType(args[0].expr);
                    if (self.typed.registry.isHeapBacked(arg_ty) and !self.isBorrowedPlace(args[0].expr)) {
                        const tmp = self.nextTmp();
                        try self.writeFmt("{{ var __pt_{d} = ", .{tmp});
                        try self.emitExpr(args[0].expr, true);
                        try self.writeFmt("; defer rt.deinitAny(@TypeOf(__pt_{d}), &__pt_{d}); rt.print(__pt_{d}); }}", .{ tmp, tmp, tmp });
                    } else {
                        try self.writeRaw("rt.print(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(")");
                    }
                }
            },
            .builtin_cmd => {
                try self.writeRaw("rt.SaintCmd.init(");
                if (self.isBorrowedPlace(args[0].expr)) {
                    try self.emitExpr(args[0].expr, false);
                    try self.writeRaw(".clone()");
                } else {
                    try self.emitExpr(args[0].expr, true);
                }
                try self.writeRaw(", ");
                if (self.isBorrowedPlace(args[1].expr)) {
                    try self.emitExpr(args[1].expr, false);
                    try self.writeRaw(".clone()");
                } else {
                    try self.emitExpr(args[1].expr, true);
                }
                try self.writeRaw(")");
            },
            .builtin_file_read_text => {
                const tmp = self.nextTmp();
                const is_temp = !self.isBorrowedPlace(args[0].expr);
                try self.writeFmt("blk_fr_{d}: {{ {s} __fp_{d} = ", .{ tmp, if (is_temp) "var" else "const", tmp });
                try self.emitExpr(args[0].expr, is_temp);
                if (is_temp) try self.writeFmt("; defer __fp_{d}.deinit()", .{tmp});
                try self.writeFmt("; break :blk_fr_{d} rt.SaintFile.read_text(__fp_{d}); }}", .{ tmp, tmp });
            },
            .builtin_file_write_text => {
                const tmp = self.nextTmp();
                const p_temp = !self.isBorrowedPlace(args[0].expr);
                const c_temp = !self.isBorrowedPlace(args[1].expr);
                try self.writeFmt("blk_fw_{d}: {{ {s} __fp_{d} = ", .{ tmp, if (p_temp) "var" else "const", tmp });
                try self.emitExpr(args[0].expr, p_temp);
                if (p_temp) try self.writeFmt("; defer __fp_{d}.deinit()", .{tmp});
                try self.writeFmt("; {s} __fc_{d} = ", .{ if (c_temp) "var" else "const", tmp });
                try self.emitExpr(args[1].expr, c_temp);
                if (c_temp) try self.writeFmt("; defer __fc_{d}.deinit()", .{tmp});
                try self.writeFmt("; break :blk_fw_{d} rt.SaintFile.write_text(__fp_{d}, __fc_{d}); }}", .{ tmp, tmp, tmp });
            },
            .builtin_file_open => {
                const tmp = self.nextTmp();
                const is_temp = !self.isBorrowedPlace(args[0].expr);
                try self.writeFmt("blk_fo_{d}: {{ {s} __fp_{d} = ", .{ tmp, if (is_temp) "var" else "const", tmp });
                try self.emitExpr(args[0].expr, is_temp);
                if (is_temp) try self.writeFmt("; defer __fp_{d}.deinit()", .{tmp});
                try self.writeFmt("; break :blk_fo_{d} rt.SaintFile.open(__fp_{d}); }}", .{ tmp, tmp });
            },
            .extern_fn => |ename| {
                try self.writeFmt("{s}(", .{ename});
                for (args, 0..) |arg, idx| {
                    if (idx > 0) try self.writeRaw(", ");
                    try self.emitExpr(arg.expr, false);
                }
                try self.writeRaw(")");
            },
            .builtin_tcp_listener_bind => {
                const tmp = self.nextTmp();
                const is_temp = !self.isBorrowedPlace(args[0].expr);
                try self.writeFmt("blk_tl_{d}: {{ {s} __ta_{d} = ", .{ tmp, if (is_temp) "var" else "const", tmp });
                try self.emitExpr(args[0].expr, is_temp);
                if (is_temp) try self.writeFmt("; defer __ta_{d}.deinit()", .{tmp});
                try self.writeFmt("; break :blk_tl_{d} net.SaintTcpListener.bind(__ta_{d}); }}", .{ tmp, tmp });
            },
            .builtin_tcp_stream_connect => {
                const tmp = self.nextTmp();
                const is_temp = !self.isBorrowedPlace(args[0].expr);
                try self.writeFmt("blk_tc_{d}: {{ {s} __ta_{d} = ", .{ tmp, if (is_temp) "var" else "const", tmp });
                try self.emitExpr(args[0].expr, is_temp);
                if (is_temp) try self.writeFmt("; defer __ta_{d}.deinit()", .{tmp});
                try self.writeFmt("; break :blk_tc_{d} net.SaintTcpStream.connect(__ta_{d}); }}", .{ tmp, tmp });
            },
            .builtin_udp_socket_bind => {
                const tmp = self.nextTmp();
                const is_temp = !self.isBorrowedPlace(args[0].expr);
                try self.writeFmt("blk_ub_{d}: {{ {s} __ta_{d} = ", .{ tmp, if (is_temp) "var" else "const", tmp });
                try self.emitExpr(args[0].expr, is_temp);
                if (is_temp) try self.writeFmt("; defer __ta_{d}.deinit()", .{tmp});
                try self.writeFmt("; break :blk_ub_{d} net.SaintUdpSocket.bind(__ta_{d}); }}", .{ tmp, tmp });
            },
            .builtin_http_get => {
                try self.writeRaw("net.http_get(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(")");
            },
            .builtin_http_post => {
                try self.writeRaw("net.http_post(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(", ");
                try self.emitExpr(args[1].expr, false);
                try self.writeRaw(")");
            },
            .builtin_audio_start_headless => {
                try self.writeRaw("audio.SaintAudioStream.start_headless(");
                try self.emitLvaluePtr(args[0].expr);
                try self.writeRaw(")");
            },
            .builtin_audio_start => {
                try self.writeRaw("audio.SaintAudioStream.start(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(", ");
                try self.emitLvaluePtr(args[1].expr);
                try self.writeRaw(")");
            },
            .builtin_cli_parse => |sid| {
                const sdef = self.typed.registry.structs.items[sid];
                try self.writeFmt("St_{s}.parse()", .{sdef.name});
            },
            .builtin_ui_panel => {
                try self.writeRaw("ui.panel(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(")");
            },
            .builtin_ui_end_panel => try self.writeRaw("ui.end_panel()"),
            .builtin_ui_label => {
                try self.writeRaw("ui.label(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(")");
            },
            .builtin_ui_button => {
                try self.writeRaw("ui.button(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(")");
            },
            .builtin_ui_input => {
                try self.writeRaw("ui.input(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(", ");
                try self.emitExpr(args[1].expr, false);
                try self.writeRaw(")");
            },
            .builtin_ui_slider => {
                try self.writeRaw("ui.slider(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(", ");
                try self.emitExpr(args[1].expr, false);
                try self.writeRaw(", ");
                try self.emitExpr(args[2].expr, false);
                try self.writeRaw(", ");
                try self.emitExpr(args[3].expr, false);
                try self.writeRaw(")");
            },
            .builtin_ui_canvas => {
                try self.writeRaw("ui.canvas(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(", ");
                try self.emitExpr(args[1].expr, false);
                try self.writeRaw(")");
            },
            .builtin_ui_a11y_count => try self.writeRaw("ui.a11y_node_count()"),
            .builtin_ui_a11y_has => {
                try self.writeRaw("ui.a11y_has_node(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(", ");
                try self.emitExpr(args[1].expr, false);
                try self.writeRaw(")");
            },
            .builtin_ui_layout_width => try self.writeRaw("ui.ui_layout_width()"),
            .builtin_ui_layout_height => try self.writeRaw("ui.ui_layout_height()"),
            .builtin_type_default => |ty| try self.emitDefaultForType(ty),
            .builtin_container_new => |ty| {
                try self.emitType(ty);
                try self.writeRaw(".init()");
            },
            .builtin_atomic_new => |ty| {
                try self.emitType(ty);
                try self.writeRaw(".init(");
                try self.emitExpr(args[0].expr, false);
                try self.writeRaw(")");
            },
            .option_some => {
                try self.writeRaw(".{ .some = ");
                try self.emitExpr(args[0].expr, true);
                try self.writeRaw(" }");
            },
            .result_ok => {
                if (args.len == 0) {
                    try self.writeRaw(".{ .ok = {} }");
                } else {
                    try self.writeRaw(".{ .ok = ");
                    try self.emitExpr(args[0].expr, true);
                    try self.writeRaw(" }");
                }
            },
            .result_err => {
                try self.writeRaw(".{ .err = ");
                try self.emitExpr(args[0].expr, true);
                try self.writeRaw(" }");
            },
            .enum_variant => |ev| {
                try self.writeFmt(".{{ .v_{s} = ", .{ev.variant_name});
                if (args.len == 1) {
                    try self.emitExpr(args[0].expr, true);
                } else {
                    try self.writeRaw(".{ ");
                    for (args, 0..) |a, idx| {
                        if (idx > 0) try self.writeRaw(", ");
                        try self.emitExpr(a.expr, true);
                    }
                    try self.writeRaw(" }");
                }
                try self.writeRaw(" }");
            },
            .user_fn => |fname| {
                const fn_def = self.typed.registry.fns.get(fname).?;
                const zig_name = if (std.mem.eql(u8, fname, "main")) "saint_main" else fname;
                try self.writeFmt("{s}(", .{zig_name});
                for (args, fn_def.params, 0..) |arg, param, idx| {
                    if (idx > 0) try self.writeRaw(", ");
                    switch (param.mode) {
                        .let => {
                            if (param.ty.isPrimitive()) {
                                try self.emitExpr(arg.expr, false);
                            } else {
                                try self.writeRaw("&(");
                                try self.emitExpr(arg.expr, false);
                                try self.writeRaw(")");
                            }
                        },
                        .inout => try self.emitLvaluePtr(arg.expr),
                        .move => try self.emitExpr(arg.expr, true),
                    }
                }
                try self.writeRaw(")");
            },
            .method => |mk| {
                const recv = callee.kind.field_access.object;
                switch (mk) {
                    .list_push => try self.emitMutMethod1(recv, "push", args[0].expr, true),
                    .list_len, .map_len, .set_len, .slot_map_len, .linked_list_len, .ring_buffer_len, .string_len => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".len()");
                    },
                    .list_resize => try self.emitMutMethod1(recv, "resize", args[0].expr, false),
                    .list_clone, .string_clone, .value_clone, .map_clone, .set_clone, .slot_map_clone, .graph_clone, .tree_clone, .linked_list_clone => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".clone()");
                    },
                    .string_to_owned, .list_to_owned => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".to_owned()");
                    },
                    .string_trim => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(if (self.in_react) ".trimScratch()" else ".trim()");
                    },
                    .string_as_cstr => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".as_cstr()");
                    },
                    .cmd_pipe => {
                        const tmp = self.nextTmp();
                        try self.writeFmt("blk_cp_{d}: {{ var __c_{d} = ", .{ tmp, tmp });
                        try self.emitExpr(recv, true);
                        try self.writeFmt("; break :blk_cp_{d} __c_{d}.pipe(", .{ tmp, tmp });
                        try self.emitExpr(args[0].expr, true);
                        try self.writeRaw("); }");
                    },
                    .cmd_output => {
                        const tmp = self.nextTmp();
                        try self.writeFmt("blk_co_{d}: {{ var __c_{d} = ", .{ tmp, tmp });
                        try self.emitExpr(recv, true);
                        try self.writeFmt("; break :blk_co_{d} __c_{d}.output(); }}", .{ tmp, tmp });
                    },
                    .cmd_spawn => {
                        const tmp = self.nextTmp();
                        try self.writeFmt("blk_cs_{d}: {{ var __c_{d} = ", .{ tmp, tmp });
                        try self.emitExpr(recv, true);
                        try self.writeFmt("; break :blk_cs_{d} __c_{d}.spawn(); }}", .{ tmp, tmp });
                    },
                    .file_read_text => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".read_text()");
                    },
                    .file_write_text => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".write_text(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(")");
                    },
                    .file_close => {
                        try self.emitConsumingMethod0(recv, "close");
                    },
                    .process_wait => {
                        try self.emitConsumingMethod0(recv, "wait");
                    },
                    .tcp_listener_port, .udp_port => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".port()");
                    },
                    .tcp_listener_accept => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").accept()");
                    },
                    .tcp_listener_close, .udp_close => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").close()");
                    },
                    .tcp_stream_read => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").read()");
                    },
                    .tcp_stream_write => try self.emitMutMethod1(recv, "write", args[0].expr, false),
                    .tcp_stream_close => try self.emitConsumingMethod0(recv, "close"),
                    .udp_send_to => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").send_to(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(", ");
                        try self.emitExpr(args[1].expr, false);
                        try self.writeRaw(")");
                    },
                    .udp_recv_from => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").recv_from()");
                    },
                    .audio_frames_processed => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".frames_processed()");
                    },
                    .audio_stop => try self.emitConsumingMethod0(recv, "stop"),
                    .map_insert => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").insert(");
                        try self.emitExpr(args[0].expr, true);
                        try self.writeRaw(", ");
                        try self.emitExpr(args[1].expr, true);
                        try self.writeRaw(")");
                    },
                    .map_get => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".get(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(")");
                    },
                    .map_contains, .set_contains => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".contains(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(")");
                    },
                    .map_remove, .set_remove, .slot_map_remove, .tree_remove, .linked_list_remove => {
                        try self.emitMutMethod1(recv, "remove", args[0].expr, false);
                    },
                    .set_insert, .slot_map_insert => {
                        try self.emitMutMethod1(recv, "insert", args[0].expr, true);
                    },
                    .slot_map_get, .graph_get, .tree_get, .linked_list_get => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".get(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(")");
                    },
                    .graph_add_node => try self.emitMutMethod1(recv, "add_node", args[0].expr, true),
                    .graph_add_edge => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").add_edge(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(", ");
                        try self.emitExpr(args[1].expr, false);
                        try self.writeRaw(", ");
                        try self.emitExpr(args[2].expr, true);
                        try self.writeRaw(")");
                    },
                    .graph_remove_node => try self.emitMutMethod1(recv, "remove_node", args[0].expr, false),
                    .graph_neighbors => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".neighbors(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(")");
                    },
                    .graph_node_count => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".node_count()");
                    },
                    .tree_add_root => try self.emitMutMethod1(recv, "add_root", args[0].expr, true),
                    .tree_add_child => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").add_child(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(", ");
                        try self.emitExpr(args[1].expr, true);
                        try self.writeRaw(")");
                    },
                    .tree_parent => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".parent(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(")");
                    },
                    .tree_children => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".children(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(")");
                    },
                    .linked_list_push_back => try self.emitMutMethod1(recv, "push_back", args[0].expr, true),
                    .linked_list_push_front => try self.emitMutMethod1(recv, "push_front", args[0].expr, true),
                    .linked_list_pop_front => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").pop_front()");
                    },
                    .linked_list_pop_back => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").pop_back()");
                    },
                    .ring_buffer_push => try self.emitMutMethod1(recv, "push", args[0].expr, true),
                    .ring_buffer_pop => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").pop()");
                    },
                    .ring_buffer_is_empty => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".is_empty()");
                    },
                    .ring_buffer_is_full => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".is_full()");
                    },
                    .channel_send => try self.emitMutMethod1(recv, "send", args[0].expr, true),
                    .channel_recv => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").recv()");
                    },
                    .channel_try_recv => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").try_recv()");
                    },
                    .channel_close => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").close()");
                    },
                    .atomic_load => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".load()");
                    },
                    .atomic_store => try self.emitMutMethod1(recv, "store", args[0].expr, false),
                    .atomic_fetch_add => try self.emitMutMethod1(recv, "fetch_add", args[0].expr, false),
                }
            },
        }
    }

    fn emitMutMethod1(self: *ZigCodegen, recv: *const ast.Expr, name: []const u8, arg: *const ast.Expr, owned: bool) !void {
        try self.writeRaw("(");
        try self.emitLvaluePtr(recv);
        try self.writeFmt(").{s}(", .{name});
        try self.emitExpr(arg, owned);
        try self.writeRaw(")");
    }

    fn emitConsumingMethod0(self: *ZigCodegen, recv: *const ast.Expr, name: []const u8) !void {
        if (recv.kind == .path) {
            if (self.typed.ident_refs.get(recv)) |vi| {
                if (self.mvs.ever_moved_vars.contains(vi.id)) {
                    const t = self.nextTmp();
                    try self.writeFmt("blk_cm_{d}: {{ v_{d}_moved = true; break :blk_cm_{d} (&v_{d}).{s}(); }}", .{ t, vi.id, t, vi.id, name });
                    return;
                }
            }
        }
        try self.writeRaw("(");
        try self.emitLvaluePtr(recv);
        try self.writeFmt(").{s}()", .{name});
    }

    fn emitVarPrefix(self: *ZigCodegen, vid: VarId) !void {
        if (self.parallel_ctx_vars) |set| {
            if (set.contains(vid)) {
                try self.writeFmt("ctx.v_{d}", .{vid});
                return;
            }
        }
        try self.writeFmt("v_{d}", .{vid});
    }

    fn emitLvalue(self: *ZigCodegen, expr: *const ast.Expr) anyerror!void {
        switch (expr.kind) {
            .path => {
                if (self.typed.ident_refs.get(expr)) |vi| {
                    if (self.conc.getLock(vi.id)) |li| {
                        if (li.kind == .mutex or li.kind == .rwlock) {
                            try self.emitVarPrefix(vi.id);
                            try self.writeRaw(".data");
                            return;
                        }
                    }
                    if (self.isPtrVar(vi)) {
                        try self.emitVarPrefix(vi.id);
                        try self.writeRaw(".*");
                    } else {
                        try self.emitVarPrefix(vi.id);
                        if (self.parallel_ctx_vars != null and self.parallel_ctx_vars.?.contains(vi.id)) {
                            try self.writeRaw(".*");
                        }
                    }
                }
            },
            .field_access => |fa| {
                try self.emitLvalue(fa.object);
                try self.writeFmt(".{s}", .{fa.field});
            },
            .index => |ix| {
                try self.writeRaw("(");
                try self.emitLvaluePtr(ix.object);
                try self.writeRaw(").atPtr(");
                try self.emitExpr(ix.index, false);
                try self.writeRaw(").*");
            },
            else => try self.emitExpr(expr, false),
        }
    }

    fn emitLvaluePtr(self: *ZigCodegen, expr: *const ast.Expr) anyerror!void {
        switch (expr.kind) {
            .path => {
                if (self.typed.ident_refs.get(expr)) |vi| {
                    if (self.conc.getLock(vi.id)) |li| {
                        if (li.kind == .mutex or li.kind == .rwlock) {
                            try self.writeRaw("&");
                            try self.emitVarPrefix(vi.id);
                            try self.writeRaw(".data");
                            return;
                        }
                    }
                    if (self.isPtrVar(vi) or (self.parallel_ctx_vars != null and self.parallel_ctx_vars.?.contains(vi.id))) {
                        try self.emitVarPrefix(vi.id);
                    } else {
                        try self.writeFmt("&v_{d}", .{vi.id});
                    }
                }
            },
            .field_access => |fa| {
                try self.writeRaw("&(");
                try self.emitLvalue(fa.object);
                try self.writeFmt(".{s})", .{fa.field});
            },
            .index => |ix| {
                try self.writeRaw("(");
                try self.emitLvaluePtr(ix.object);
                try self.writeRaw(").atPtr(");
                try self.emitExpr(ix.index, false);
                try self.writeRaw(")");
            },
            else => {
                try self.writeRaw("&(");
                try self.emitExpr(expr, false);
                try self.writeRaw(")");
            },
        }
    }

    fn emitType(self: *ZigCodegen, ty: *const Type) anyerror!void {
        switch (ty.*) {
            .void_t => try self.writeRaw("void"),
            .never_t => try self.writeRaw("noreturn"),
            .bool_t => try self.writeRaw("bool"),
            .char_t => try self.writeRaw("u8"),
            .string_t => try self.writeRaw("rt.SaintString"),
            .int_t => |k| try self.writeRaw(k.zigName()),
            .range_int_t => try self.writeRaw("i64"),
            .float_t => |k| try self.writeRaw(k.zigName()),
            .file_t => try self.writeRaw("rt.SaintFile"),
            .cmd_t => try self.writeRaw("rt.SaintCmd"),
            .cmd_output_t => try self.writeRaw("rt.SaintCmdOutput"),
            .handle_t => try self.writeRaw("rt.SaintHandle"),
            .typestate_t => |ts| switch (ts.kind) {
                .file => try self.writeRaw("rt.SaintOpenFile"),
                .process => try self.writeRaw("rt.SaintProcess"),
                .tcp_stream => try self.writeRaw("net.SaintTcpStream"),
                .audio_stream => try self.writeRaw("audio.SaintAudioStream"),
            },
            .tcp_listener_t => try self.writeRaw("net.SaintTcpListener"),
            .udp_socket_t => try self.writeRaw("net.SaintUdpSocket"),
            .raw_ptr_t => |p| {
                try self.writeRaw("[*c]");
                try self.emitType(p);
            },
            .error_t => try self.writeRaw("void"),
            .list_t => |inner| {
                try self.writeRaw("rt.SaintList(");
                try self.emitType(inner);
                try self.writeRaw(")");
            },
            .option_t => |inner| {
                try self.writeRaw("rt.SaintOption(");
                try self.emitType(inner);
                try self.writeRaw(")");
            },
            .result_t => |r| {
                try self.writeRaw("rt.SaintResult(");
                try self.emitType(r.ok);
                try self.writeRaw(", ");
                try self.emitType(r.err);
                try self.writeRaw(")");
            },
            .map_t => |m| {
                try self.writeRaw("rt.SaintMap(");
                try self.emitType(m.key);
                try self.writeRaw(", ");
                try self.emitType(m.val);
                try self.writeRaw(")");
            },
            .set_t => |s| {
                try self.writeRaw("rt.SaintSet(");
                try self.emitType(s);
                try self.writeRaw(")");
            },
            .slot_map_t => |s| {
                try self.writeRaw("rt.SaintSlotMap(");
                try self.emitType(s);
                try self.writeRaw(")");
            },
            .graph_t => |g| {
                try self.writeRaw("rt.SaintGraph(");
                try self.emitType(g.node);
                try self.writeRaw(", ");
                try self.emitType(g.edge);
                try self.writeRaw(")");
            },
            .tree_t => |t| {
                try self.writeRaw("rt.SaintTree(");
                try self.emitType(t);
                try self.writeRaw(")");
            },
            .linked_list_t => |l| {
                try self.writeRaw("rt.SaintLinkedList(");
                try self.emitType(l);
                try self.writeRaw(")");
            },
            .ring_buffer_t => |rb| {
                try self.writeRaw("rt.SaintRingBuffer(");
                try self.emitType(rb.elem);
                try self.writeFmt(", {d})", .{rb.cap});
            },
            .channel_t => |c| {
                try self.writeRaw("rt.SaintChannel(");
                try self.emitType(c);
                try self.writeRaw(")");
            },
            .atomic_t => |at| {
                try self.writeRaw("rt.SaintAtomic(");
                try self.emitType(at);
                try self.writeRaw(")");
            },
            .struct_t => |id| try self.writeFmt("St_{s}", .{self.typed.registry.structs.items[id].name}),
            .enum_t => |id| try self.writeFmt("St_{s}", .{self.typed.registry.enums.items[id].name}),
            .machine_t => |id| try self.writeFmt("St_{s}", .{self.typed.registry.machines.items[id].name}),
        }
    }

    fn emitDefaultForType(self: *ZigCodegen, ty: *const Type) !void {
        try self.writeRaw("rt.defaultAny(");
        try self.emitType(ty);
        try self.writeRaw(")");
    }

    fn emitZigString(self: *ZigCodegen, s: []const u8) !void {
        try self.writeRaw("\"");
        for (s) |c| {
            switch (c) {
                '\n' => try self.writeRaw("\\n"),
                '\r' => try self.writeRaw("\\r"),
                '\t' => try self.writeRaw("\\t"),
                '\\' => try self.writeRaw("\\\\"),
                '"' => try self.writeRaw("\\\""),
                else => try self.out.append(self.allocator, c),
            }
        }
        try self.writeRaw("\"");
    }

    fn isPtrVar(self: *const ZigCodegen, vi: types_mod.VarInfo) bool {
        _ = self;
        if (vi.is_loop_inout) return true;
        if (vi.param_mode) |pm| {
            if (pm == .inout) return true;
            if (pm == .let and !vi.ty.isPrimitive()) return true;
        }
        return false;
    }

    fn isBorrowedPlace(self: *const ZigCodegen, expr: *const ast.Expr) bool {
        return switch (expr.kind) {
            .path => self.typed.ident_refs.contains(expr),
            .field_access => |fa| self.isBorrowedPlace(fa.object),
            .index => |ix| self.isBorrowedPlace(ix.object),
            .string_lit => true,
            else => false,
        };
    }

    fn nextTmp(self: *ZigCodegen) usize {
        self.tmp_counter += 1;
        return self.tmp_counter;
    }

    fn writeIndent(self: *ZigCodegen) !void {
        var i: usize = 0;
        while (i < self.indent) : (i += 1) {
            try self.out.appendSlice(self.allocator, "    ");
        }
    }

    fn writeRaw(self: *ZigCodegen, s: []const u8) !void {
        try self.out.appendSlice(self.allocator, s);
    }

    fn writeLine(self: *ZigCodegen, s: []const u8) !void {
        if (s.len > 0) {
            try self.writeIndent();
            try self.out.appendSlice(self.allocator, s);
        }
        try self.out.append(self.allocator, '\n');
    }

    fn writeFmt(self: *ZigCodegen, comptime fmt: []const u8, args: anytype) !void {
        const formatted = try std.fmt.allocPrint(self.allocator, fmt, args);
        defer self.allocator.free(formatted);
        try self.out.appendSlice(self.allocator, formatted);
    }
};

pub fn buildExecutable(allocator: std.mem.Allocator, io: std.Io, zig_source: []const u8, opts: BuildOptions) !u8 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, opts.cache_dir);

    const rt_path = try std.fmt.allocPrint(allocator, "{s}/saint_rt.zig", .{opts.cache_dir});
    defer allocator.free(rt_path);
    const main_path = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{opts.cache_dir});
    defer allocator.free(main_path);

    try cwd.writeFile(io, .{ .sub_path = rt_path, .data = embedded_runtime });
    if (opts.uses_net) {
        const p = try std.fmt.allocPrint(allocator, "{s}/saint_net.zig", .{opts.cache_dir});
        defer allocator.free(p);
        try cwd.writeFile(io, .{ .sub_path = p, .data = embedded_net });
    }
    if (opts.uses_audio) {
        const p = try std.fmt.allocPrint(allocator, "{s}/saint_audio.zig", .{opts.cache_dir});
        defer allocator.free(p);
        try cwd.writeFile(io, .{ .sub_path = p, .data = embedded_audio });
    }
    if (opts.uses_ui) {
        const p = try std.fmt.allocPrint(allocator, "{s}/saint_ui.zig", .{opts.cache_dir});
        defer allocator.free(p);
        try cwd.writeFile(io, .{ .sub_path = p, .data = embedded_ui });
    }
    try cwd.writeFile(io, .{ .sub_path = main_path, .data = zig_source });

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    const emit_arg = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{opts.output_path});
    defer allocator.free(emit_arg);

    try argv.append(allocator, "zig");
    try argv.append(allocator, "build-exe");
    try argv.append(allocator, main_path);
    try argv.append(allocator, emit_arg);
    if (opts.link_libc or opts.c_libs.len > 0) {
        try argv.append(allocator, "-lc");
    }
    var owned_lflags: std.ArrayList([]const u8) = .empty;
    defer {
        for (owned_lflags.items) |lf| allocator.free(lf);
        owned_lflags.deinit(allocator);
    }
    for (opts.c_libs) |lib| {
        if (std.mem.eql(u8, lib, "c")) continue;
        const flag = try std.fmt.allocPrint(allocator, "-l{s}", .{lib});
        try owned_lflags.append(allocator, flag);
        try argv.append(allocator, flag);
    }
    if (opts.release) {
        try argv.append(allocator, "-OReleaseFast");
    }
    if (opts.target) |t| {
        try argv.append(allocator, "-target");
        try argv.append(allocator, t);
    }

    const res = try std.process.run(allocator, io, .{
        .argv = argv.items,
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (res.stderr.len > 0) {
        std.debug.print("{s}", .{res.stderr});
    }

    return switch (res.term) {
        .exited => |code| code,
        else => 1,
    };
}
