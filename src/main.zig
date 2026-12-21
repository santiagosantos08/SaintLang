const std = @import("std");
const span_mod = @import("span.zig");
const Diagnostics = span_mod.Diagnostics;
const Lexer = @import("lexer.zig").Lexer;
const Parser = @import("parser.zig").Parser;
const Checker = @import("checker.zig").Checker;
const CheckerOptions = @import("checker.zig").CheckerOptions;
const MvsChecker = @import("mvs.zig").MvsChecker;
const codegen = @import("codegen_zig.zig");

pub const CompileResult = struct {
    ok: bool,
    zig_source: ?[]const u8 = null,
};

/// Runs the full SaintLang M1 frontend + safety + Zig codegen pipeline in memory:
/// Lexer -> Parser -> AST -> Type Checker -> MVS Safety Checker -> Zig Codegen
/// (DCE pass slots cleanly between MVS and Codegen in M4.)
pub fn compileSource(
    gpa: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    diags: *Diagnostics,
    options: CheckerOptions,
) !CompileResult {
    const file_id = try diags.addFile(path, source);

    // Phase 1: Lexer
    var lexer = Lexer.init(gpa, file_id, source, diags);
    const tokens = try lexer.tokenize();
    defer gpa.free(tokens);
    if (diags.hasErrors()) return .{ .ok = false };

    // Arena for AST, TypedProgram/HIR, and MVS analysis
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Phase 2: Parser -> AST
    var parser = Parser.init(a, tokens, diags);
    const program = try parser.parseProgram();
    if (diags.hasErrors()) return .{ .ok = false };

    // Phase 3: Type Checker + Exhaustive Match Checker
    var checker = try Checker.init(a, diags, options);
    defer checker.deinit();
    try checker.check(&program);
    if (diags.hasErrors()) return .{ .ok = false };

    // Phase 4: MVS Move Tracking + Call-Site Exclusivity Checker
    var mvs_checker = MvsChecker.init(a, diags, &checker.typed);
    const mvs_res = try mvs_checker.check(&program);
    if (diags.hasErrors()) return .{ .ok = false };

    // Phase 5: (Future M4 Whole-Program DCE hook goes here)

    // Phase 6: Zig Codegen
    var gen = codegen.ZigCodegen.init(gpa, &checker.typed, &mvs_res);
    defer gen.deinit();
    const generated = try gen.generate(&program);
    const owned = try gpa.dupe(u8, generated);

    return .{
        .ok = true,
        .zig_source = owned,
    };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        printUsage();
        std.process.exit(1);
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        printUsage();
        return;
    }
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        std.debug.print("saint 0.1.0 (Milestone 1)\n", .{});
        return;
    }

    const is_run = std.mem.eql(u8, cmd, "run");
    const is_build = std.mem.eql(u8, cmd, "build");
    const is_check = std.mem.eql(u8, cmd, "check");

    if (!is_run and !is_build and !is_check) {
        std.debug.print("error: unknown subcommand '{s}'\n", .{cmd});
        printUsage();
        std.process.exit(1);
    }

    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var release = false;
    var warn_implicit_default = false;

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--release")) {
            release = true;
        } else if (std.mem.eql(u8, a, "-Wimplicit-default")) {
            warn_implicit_default = true;
        } else if (std.mem.eql(u8, a, "-o") and i + 1 < args.len) {
            i += 1;
            output_path = args[i];
        } else if (std.mem.eql(u8, a, "--target") and i + 1 < args.len) {
            i += 1;
            target = args[i];
        } else if (!std.mem.startsWith(u8, a, "-") and input_path == null) {
            input_path = a;
        } else {
            std.debug.print("error: unrecognized argument '{s}'\n", .{a});
            std.process.exit(1);
        }
    }

    const file_path = input_path orelse {
        std.debug.print("error: missing input .st file\n", .{});
        printUsage();
        std.process.exit(1);
    };

    const source = std.Io.Dir.cwd().readFileAlloc(io, file_path, gpa, .unlimited) catch |err| {
        std.debug.print("error: could not read '{s}': {s}\n", .{ file_path, @errorName(err) });
        std.process.exit(1);
    };
    defer gpa.free(source);

    var diags = Diagnostics.init(gpa);
    defer diags.deinit();

    const res = try compileSource(gpa, file_path, source, &diags, .{
        .warn_implicit_default = warn_implicit_default,
    });
    diags.printAll();

    if (!res.ok) {
        std.process.exit(1);
    }
    const zig_src = res.zig_source.?;
    defer gpa.free(zig_src);

    if (is_check) {
        return;
    }

    const default_bin = if (is_run)
        ".saint-cache/saint_app"
    else
        try deriveOutputName(arena, file_path);

    const out_bin = output_path orelse default_bin;

    const exit_code = try codegen.buildExecutable(gpa, io, zig_src, .{
        .release = release,
        .target = target,
        .output_path = out_bin,
    });
    if (exit_code != 0) {
        std.process.exit(exit_code);
    }

    if (is_run) {
        const exec_path = if (std.mem.indexOfScalar(u8, out_bin, '/') != null)
            out_bin
        else
            try std.fmt.allocPrint(arena, "./{s}", .{out_bin});

        var child = try std.process.spawn(io, .{
            .argv = &.{exec_path},
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        });
        const term = try child.wait(io);
        switch (term) {
            .exited => |code| if (code != 0) std.process.exit(code),
            else => std.process.exit(1),
        }
    }
}

fn deriveOutputName(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    const base = std.fs.path.basename(input);
    if (std.mem.endsWith(u8, base, ".st")) {
        return allocator.dupe(u8, base[0 .. base.len - 3]);
    }
    return allocator.dupe(u8, base);
}

fn printUsage() void {
    std.debug.print(
        \\SaintLang Compiler (saint v0.1.0 - Milestone 1)
        \\
        \\Usage:
        \\  saint run <file.st> [--release] [-Wimplicit-default]
        \\  saint build <file.st> [-o <out>] [--release] [--target <triple>] [-Wimplicit-default]
        \\  saint check <file.st> [-Wimplicit-default]
        \\
    , .{});
}

// Pull in unit tests from all compiler modules.
test {
    _ = @import("lexer.zig");
    _ = @import("parser.zig");
    _ = @import("mvs.zig");
}

test "MVS allows disjoint struct fields and distinct constant indices" {
    const gpa = std.testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();

    const src =
        \\struct Pair {
        \\    x: int
        \\    y: int
        \\}
        \\fn swap(inout a: int, inout b: int) {
        \\    let t = a
        \\    a = b
        \\    b = t
        \\}
        \\fn main() {
        \\    var p = Pair { x: 1, y: 2 }
        \\    swap(inout p.x, inout p.y)
        \\    var xs: List<int> = [10, 20]
        \\    swap(inout xs[0], inout xs[1])
        \\}
    ;
    const res = try compileSource(gpa, "disjoint.st", src, &diags, .{});
    if (res.zig_source) |z| gpa.free(z);
    try std.testing.expect(res.ok);
    try std.testing.expect(!diags.hasErrors());
}

test "MVS rejects dynamic list index aliasing and let+inout overlap" {
    const gpa = std.testing.allocator;
    {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        const src =
            \\fn swap(inout a: int, inout b: int) {}
            \\fn main() {
            \\    var xs: List<int> = [1, 2]
            \\    let i = 0
            \\    let j = 1
            \\    swap(inout xs[i], inout xs[j])
            \\}
        ;
        const res = try compileSource(gpa, "dyn_idx.st", src, &diags, .{});
        if (res.zig_source) |z| gpa.free(z);
        try std.testing.expect(!res.ok);
    }
    {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        const src =
            \\fn add_to(inout dst: int, let src: int) { dst += src }
            \\fn main() {
            \\    var a = 5
            \\    add_to(inout a, a)
            \\}
        ;
        const res = try compileSource(gpa, "let_inout.st", src, &diags, .{});
        if (res.zig_source) |z| gpa.free(z);
        try std.testing.expect(!res.ok);
    }
}

test "MVS branch move merge and reassignment restore" {
    const gpa = std.testing.allocator;
    {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        const src =
            \\fn take(move xs: List<int>) {}
            \\fn main() {
            \\    var xs: List<int> = [1, 2]
            \\    if true {
            \\        take(move xs)
            \\    }
            \\    print(xs.len())
            \\}
        ;
        const res = try compileSource(gpa, "branch_move.st", src, &diags, .{});
        if (res.zig_source) |z| gpa.free(z);
        try std.testing.expect(!res.ok);
    }
    {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        const src =
            \\fn take(move xs: List<int>) {}
            \\fn main() {
            \\    var xs: List<int> = [1, 2]
            \\    take(move xs)
            \\    xs = [3, 4]
            \\    print(xs.len())
            \\}
        ;
        const res = try compileSource(gpa, "reassign.st", src, &diags, .{});
        if (res.zig_source) |z| gpa.free(z);
        try std.testing.expect(res.ok);
    }
}

test "Reserved future keyword and -Wimplicit-default" {
    const gpa = std.testing.allocator;
    {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        const src =
            \\fn main() {
            \\    let parallel = 1
            \\}
        ;
        const res = try compileSource(gpa, "reserved.st", src, &diags, .{});
        if (res.zig_source) |z| gpa.free(z);
        try std.testing.expect(!res.ok);
    }
    {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        const src =
            \\struct Config {
            \\    host: string
            \\    port: int = 8080
            \\}
            \\fn main() {
            \\    let c = Config { host: "localhost" }
            \\    print(c.port)
            \\}
        ;
        const res = try compileSource(gpa, "implicit_default.st", src, &diags, .{ .warn_implicit_default = true });
        if (res.zig_source) |z| gpa.free(z);
        try std.testing.expect(res.ok);
        try std.testing.expect(diags.warning_count > 0);
    }
}
