const std = @import("std");
const ast = @import("ast.zig");
const types_mod = @import("types.zig");
const Type = types_mod.Type;
const VarId = types_mod.VarId;
const checker_mod = @import("checker.zig");
const TypedProgram = checker_mod.TypedProgram;
const mvs_mod = @import("mvs.zig");
const MvsResult = mvs_mod.MvsResult;

pub const embedded_runtime = @embedFile("runtime/saint_rt.zig");

pub const BuildOptions = struct {
    release: bool = false,
    target: ?[]const u8 = null,
    output_path: []const u8,
    cache_dir: []const u8 = ".saint-cache",
};

pub const ZigCodegen = struct {
    allocator: std.mem.Allocator,
    typed: *const TypedProgram,
    mvs: *const MvsResult,
    out: std.ArrayList(u8) = .empty,
    indent: usize = 0,
    tmp_counter: usize = 0,

    pub fn init(allocator: std.mem.Allocator, typed: *const TypedProgram, mvs: *const MvsResult) ZigCodegen {
        return .{
            .allocator = allocator,
            .typed = typed,
            .mvs = mvs,
        };
    }

    pub fn deinit(self: *ZigCodegen) void {
        self.out.deinit(self.allocator);
    }

    pub fn generate(self: *ZigCodegen, program: *const ast.Program) ![]const u8 {
        try self.writeLine("const std = @import(\"std\");");
        try self.writeLine("const rt = @import(\"saint_rt.zig\");");
        try self.writeLine("");

        // Emit structs and enums first.
        for (program.decls) |*decl| {
            switch (decl.kind) {
                .struct_decl => |*s| try self.emitStruct(s),
                .enum_decl => |*e| try self.emitEnum(e),
                .fn_decl => {},
            }
        }

        // Emit functions.
        for (program.decls) |*decl| {
            if (decl.kind == .fn_decl) {
                try self.emitFn(&decl.kind.fn_decl);
            }
        }

        // Emit Zig main entrypoint wrapper.
        try self.emitMainEntry();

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

        // default()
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

        // clone()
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

        // deinit()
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

        self.indent -= 1;
        try self.writeLine("};");
        try self.writeLine("");
    }

    fn emitEnum(self: *ZigCodegen, e: *const ast.EnumDecl) !void {
        const eid = self.typed.registry.enum_by_name.get(e.name) orelse return;
        const edef = self.typed.registry.enums.items[eid];

        try self.writeFmt("const St_{s} = union(enum) {{\n", .{e.name});
        self.indent += 1;

        for (edef.variants) |v| {
            try self.writeIndent();
            try self.writeFmt("v_{s}: ", .{v.name});
            if (v.payload_types.len == 0) {
                try self.writeRaw("void,\n");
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

        // default() if @default is present
        if (edef.default_variant) |dv| {
            const v = edef.variants[dv];
            try self.writeLine("");
            try self.writeFmt("pub fn default() St_{s} {{\n", .{e.name});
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
        try self.writeFmt("pub fn clone(self: St_{s}) St_{s} {{\n", .{ e.name, e.name });
        self.indent += 1;
        try self.writeLine("return switch (self) {");
        self.indent += 1;
        for (edef.variants) |v| {
            try self.writeIndent();
            if (v.payload_types.len == 0) {
                try self.writeFmt(".v_{s} => .v_{s},\n", .{ v.name, v.name });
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
        try self.writeFmt("pub fn deinit(self: *St_{s}) void {{\n", .{e.name});
        self.indent += 1;
        try self.writeLine("switch (self.*) {");
        self.indent += 1;
        for (edef.variants) |v| {
            try self.writeIndent();
            if (v.payload_types.len == 0) {
                try self.writeFmt(".v_{s} => {{}},\n", .{v.name});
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

        try self.writeFmt("fn {s}(", .{zig_name});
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
                .move => {
                    try self.emitType(p_def.ty);
                },
            }
        }
        try self.writeRaw(") ");
        try self.emitType(fn_def.return_type);
        try self.writeRaw(" {\n");
        self.indent += 1;

        // Bind `move` parameters into mutable local copies with `defer deinit()`.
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
                // Silence Zig unused parameter warning if unused.
                try self.writeIndent();
                try self.writeFmt("_ = &v_{d};\n", .{vinfo.id});
            }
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
        try self.writeLine("rt.initRuntime(init.io);");
        try self.writeLine("defer rt.deinitRuntime();");
        switch (main_def.return_type.*) {
            .void_t => {
                try self.writeLine("saint_main();");
            },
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

    fn emitBlock(self: *ZigCodegen, block: *const ast.Block) anyerror!void {
        try self.writeLine("{");
        self.indent += 1;
        for (block.stmts) |stmt| {
            try self.emitStmt(stmt);
        }
        self.indent -= 1;
        try self.writeLine("}");
    }

    fn emitStmt(self: *ZigCodegen, stmt: *const ast.Stmt) anyerror!void {
        switch (stmt.kind) {
            .var_decl => |vd| {
                const vinfo = self.typed.var_decls.get(stmt).?;
                const is_heap = self.typed.registry.isHeapBacked(vinfo.ty);

                try self.writeIndent();
                if (vinfo.is_mut or is_heap) {
                    try self.writeFmt("var v_{d}: ", .{vinfo.id});
                } else {
                    try self.writeFmt("const v_{d}: ", .{vinfo.id});
                }
                try self.emitType(vinfo.ty);
                try self.writeRaw(" = ");
                try self.emitExpr(vd.init, true);
                try self.writeRaw(";\n");

                try self.writeIndent();
                try self.writeFmt("_ = &v_{d};\n", .{vinfo.id});

                if (is_heap) {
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
                        .else_if => |elif| {
                            try self.emitStmtInline(elif);
                        },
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
            .match_stmt => |ms| {
                try self.emitMatchStmt(&ms);
            },
            .assign_stmt => |as| {
                const target_ty = self.typed.getExprType(as.target);
                const is_heap = self.typed.registry.isHeapBacked(target_ty);

                if (as.op == .assign and is_heap) {
                    const tmp = self.nextTmp();
                    try self.writeIndent();
                    try self.writeFmt("{{ const __rhs_{d} = ", .{tmp});
                    try self.emitExpr(as.value, true);
                    try self.writeRaw("; ");

                    // Free old value before overwriting (unless variable was moved).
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

    fn emitStmtInline(self: *ZigCodegen, stmt: *const ast.Stmt) anyerror!void {
        // Used for `else if ...` without leading indent.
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

        // Strings can't be switched in Zig directly; lower to if/else chain.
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

        try self.writeIndent();
        try self.writeRaw("switch (");
        try self.emitExpr(ms.scrutinee, false);
        try self.writeRaw(") {\n");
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
                        .enum_t => {
                            if (bindings.len == 0) {
                                try self.writeFmt(".v_{s} => ", .{vname});
                            } else if (bindings.len == 1) {
                                try self.writeFmt(".v_{s} => |v_{d}| ", .{ vname, bindings[0].id });
                            } else {
                                const ptmp = self.nextTmp();
                                try self.writeFmt(".v_{s} => |__p_{d}| ", .{ vname, ptmp });
                                try self.writeRaw("{\n");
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
            .path => {
                if (self.typed.enum_unit_vals.get(expr)) |ev| {
                    if (ev.enum_id == null) {
                        try self.writeRaw(".none");
                    } else {
                        try self.writeFmt(".v_{s}", .{ev.variant_name});
                    }
                    return;
                }
                if (self.typed.ident_refs.get(expr)) |vi| {
                    const is_moved_here = self.mvs.moved_exprs.contains(expr);
                    if (is_moved_here and self.mvs.ever_moved_vars.contains(vi.id)) {
                        try self.writeFmt("blk_m_{d}: {{ v_{d}_moved = true; break :blk_m_{d} v_{d}; }}", .{ self.nextTmp(), vi.id, self.tmp_counter, vi.id });
                        return;
                    }
                    if (self.isPtrVar(vi)) {
                        try self.writeFmt("v_{d}.*", .{vi.id});
                    } else {
                        try self.writeFmt("v_{d}", .{vi.id});
                    }
                }
            },
            .struct_init => |si| {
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
                const obj_ty = self.typed.getExprType(fa.object);
                const field_ty = self.typed.getExprType(expr);
                if (is_owned_dest and self.typed.registry.isHeapBacked(field_ty)) {
                    try self.writeRaw("rt.cloneAny(");
                    try self.emitType(field_ty);
                    try self.writeRaw(", ");
                    try self.emitExpr(fa.object, false);
                    try self.writeFmt(".{s})", .{fa.field});
                } else {
                    _ = obj_ty;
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
                try self.writeRaw(switch (u.op) {
                    .neg => "-",
                    .not => "!",
                });
                try self.writeRaw("(");
                try self.emitExpr(u.operand, false);
                try self.writeRaw(")");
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
                    try self.writeFmt("; break :blk_s_{d} rt.SaintString.concat(__sl_{d}, __sr_{d}); }}", .{ tmp, tmp, tmp });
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
            .call => |c| {
                try self.emitCall(expr, c.callee, c.args);
            },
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
                // prog
                if (self.isBorrowedPlace(args[0].expr)) {
                    try self.emitExpr(args[0].expr, false);
                    try self.writeRaw(".clone()");
                } else {
                    try self.emitExpr(args[0].expr, true);
                }
                try self.writeRaw(", ");
                // args list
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
            .builtin_type_default => |ty| {
                try self.emitDefaultForType(ty);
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
                        .inout => {
                            try self.emitLvaluePtr(arg.expr);
                        },
                        .move => {
                            try self.emitExpr(arg.expr, true);
                        },
                    }
                }
                try self.writeRaw(")");
            },
            .method => |mk| {
                const recv = callee.kind.field_access.object;
                switch (mk) {
                    .list_push => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").push(");
                        try self.emitExpr(args[0].expr, true);
                        try self.writeRaw(")");
                    },
                    .list_len => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".len()");
                    },
                    .list_resize => {
                        try self.writeRaw("(");
                        try self.emitLvaluePtr(recv);
                        try self.writeRaw(").resize(");
                        try self.emitExpr(args[0].expr, false);
                        try self.writeRaw(")");
                    },
                    .list_clone, .string_clone, .value_clone => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".clone()");
                    },
                    .string_len => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".len()");
                    },
                    .string_trim => {
                        try self.emitExpr(recv, false);
                        try self.writeRaw(".trim()");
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
                }
            },
        }
    }

    fn emitLvalue(self: *ZigCodegen, expr: *const ast.Expr) anyerror!void {
        switch (expr.kind) {
            .path => {
                if (self.typed.ident_refs.get(expr)) |vi| {
                    if (self.isPtrVar(vi)) {
                        try self.writeFmt("v_{d}.*", .{vi.id});
                    } else {
                        try self.writeFmt("v_{d}", .{vi.id});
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
                    if (self.isPtrVar(vi)) {
                        try self.writeFmt("v_{d}", .{vi.id});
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
            .float_t => |k| try self.writeRaw(k.zigName()),
            .file_t => try self.writeRaw("rt.SaintFile"),
            .cmd_t => try self.writeRaw("rt.SaintCmd"),
            .cmd_output_t => try self.writeRaw("rt.SaintCmdOutput"),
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
            .struct_t => |id| {
                try self.writeFmt("St_{s}", .{self.typed.registry.structs.items[id].name});
            },
            .enum_t => |id| {
                try self.writeFmt("St_{s}", .{self.typed.registry.enums.items[id].name});
            },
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

/// Writes `.saint-cache/saint_rt.zig` and `.saint-cache/main.zig`, then invokes `zig build-exe`.
pub fn buildExecutable(allocator: std.mem.Allocator, io: std.Io, zig_source: []const u8, opts: BuildOptions) !u8 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, opts.cache_dir);

    const rt_path = try std.fmt.allocPrint(allocator, "{s}/saint_rt.zig", .{opts.cache_dir});
    defer allocator.free(rt_path);
    const main_path = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{opts.cache_dir});
    defer allocator.free(main_path);

    try cwd.writeFile(io, .{ .sub_path = rt_path, .data = embedded_runtime });
    try cwd.writeFile(io, .{ .sub_path = main_path, .data = zig_source });

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    const emit_arg = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{opts.output_path});
    defer allocator.free(emit_arg);

    try argv.append(allocator, "zig");
    try argv.append(allocator, "build-exe");
    try argv.append(allocator, main_path);
    try argv.append(allocator, emit_arg);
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
