const std = @import("std");
const span_mod = @import("span.zig");
const Diagnostics = span_mod.Diagnostics;
const ModuleLoader = @import("modules.zig").ModuleLoader;
const Checker = @import("checker.zig").Checker;
const MvsChecker = @import("mvs.zig").MvsChecker;
const ConcurrencyAnalyzer = @import("concurrency.zig").ConcurrencyAnalyzer;
const ReactivityAnalyzer = @import("reactivity.zig").ReactivityAnalyzer;
const DcePass = @import("dce.zig").DcePass;
const pkg_mod = @import("pkg.zig");
const codegen = @import("codegen_zig.zig");

pub const CompileOptions = struct {
    warn_implicit_default: bool = false,
    warn_auto_lock: bool = false,
    test_mode: bool = false,
};

pub const CompileResult = struct {
    ok: bool,
    zig_source: ?[]const u8 = null,
    uses_net: bool = false,
    uses_audio: bool = false,
    uses_ui: bool = false,
    link_libc: bool = false,
    c_libs: []const []const u8 = &.{},

    pub fn deinit(self: *CompileResult, allocator: std.mem.Allocator) void {
        if (self.zig_source) |z| allocator.free(z);
        for (self.c_libs) |l| allocator.free(l);
        if (self.c_libs.len > 0) allocator.free(self.c_libs);
    }
};

pub fn compileSourceWithIo(
    gpa: std.mem.Allocator,
    io: ?std.Io,
    path: []const u8,
    source: []const u8,
    diags: *Diagnostics,
    options: CompileOptions,
) !CompileResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Phase 1 & 2: Multi-file Module Loading (Lexer + Parser + Circular Import Detection)
    var loader = ModuleLoader.init(gpa, a, io, diags, path);
    const loaded = try loader.loadEntry(path, source);
    if (diags.hasErrors()) return .{ .ok = false };

    // Phase 3: Type Checker + Visibility + Contracts + State Machines + FFI + UI
    var checker = try Checker.init(a, diags, .{
        .warn_implicit_default = options.warn_implicit_default,
    });
    defer checker.deinit();
    try checker.checkLoaded(&loaded);
    if (diags.hasErrors()) return .{ .ok = false };

    // Phase 4: MVS Move Tracking + Exclusivity + Typestate Consumption + Scratch Escape
    var mvs_checker = MvsChecker.init(a, diags, &checker.typed);
    const mvs_res = try mvs_checker.checkLoaded(&loaded);
    if (diags.hasErrors()) return .{ .ok = false };

    // Phase 5: Static Concurrency Analysis & Lock Inference
    var conc = ConcurrencyAnalyzer.init(a, diags, &checker.typed, .{
        .warn_auto_lock = options.warn_auto_lock,
    });
    const conc_res = try conc.analyzeLoaded(&loaded);
    if (diags.hasErrors()) return .{ .ok = false };

    // Phase 6: Static Reactivity Dependency Graph (react + view)
    var react = ReactivityAnalyzer.init(a, &checker.typed);
    const react_res = try react.analyzeLoaded(&loaded);

    // Phase 7: Whole-Program Reachability DCE from main()
    var dce = DcePass.init(a, &checker.typed);
    const reach = try dce.run(&loaded);

    // Phase 8: Zig Codegen
    var gen = codegen.ZigCodegen.init(gpa, &checker.typed, &mvs_res, &conc_res, &react_res, &reach);
    defer gen.deinit();
    gen.test_mode = options.test_mode;
    const generated = try gen.generateLoaded(&loaded);
    const owned = try gpa.dupe(u8, generated);

    var libs: std.ArrayList([]const u8) = .empty;
    var lit = reach.linked_c_libs.keyIterator();
    while (lit.next()) |lp| {
        try libs.append(gpa, try gpa.dupe(u8, lp.*));
    }

    return .{
        .ok = true,
        .zig_source = owned,
        .uses_net = reach.uses_net,
        .uses_audio = reach.uses_audio,
        .uses_ui = reach.uses_ui,
        .link_libc = reach.extern_fns.count() > 0 or reach.linked_c_libs.count() > 0,
        .c_libs = try libs.toOwnedSlice(gpa),
    };
}

pub fn compileSource(
    gpa: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    diags: *Diagnostics,
    options: CompileOptions,
) !CompileResult {
    return compileSourceWithIo(gpa, null, path, source, diags, options);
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
        std.debug.print("saint 0.3.0 (Milestone 3)\n", .{});
        return;
    }

    // `saint new <name> [--cli | --app | --lib]`
    if (std.mem.eql(u8, cmd, "new")) {
        if (args.len < 3) {
            std.debug.print("error: usage: saint new <name> [--cli | --app | --lib]\n", .{});
            std.process.exit(1);
        }
        const proj_name = args[2];
        var kind: pkg_mod.ProjectKind = .cli;
        for (args[3..]) |a| {
            if (std.mem.eql(u8, a, "--app")) kind = .app;
            if (std.mem.eql(u8, a, "--lib")) kind = .lib;
            if (std.mem.eql(u8, a, "--cli")) kind = .cli;
        }
        try pkg_mod.scaffoldProject(gpa, io, proj_name, kind);
        std.debug.print("Created SaintLang {s} project '{s}'\n", .{ @tagName(kind), proj_name });
        return;
    }

    // `saint add <name> --path <dir> | --git <url>`
    if (std.mem.eql(u8, cmd, "add")) {
        if (args.len < 4) {
            std.debug.print("error: usage: saint add <name> --path <dir> | --git <url>\n", .{});
            std.process.exit(1);
        }
        const dep_name = args[2];
        var path_opt: ?[]const u8 = null;
        var git_opt: ?[]const u8 = null;
        var proj_dir: []const u8 = ".";
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--path") and i + 1 < args.len) {
                i += 1;
                path_opt = args[i];
            } else if (std.mem.eql(u8, args[i], "--git") and i + 1 < args.len) {
                i += 1;
                git_opt = args[i];
            } else if (std.mem.eql(u8, args[i], "--dir") and i + 1 < args.len) {
                i += 1;
                proj_dir = args[i];
            }
        }
        try pkg_mod.addDependency(gpa, io, proj_dir, dep_name, path_opt, git_opt);
        std.debug.print("Added dependency '{s}' to pkg.toml & pkg.lock\n", .{dep_name});
        return;
    }

    const is_run = std.mem.eql(u8, cmd, "run");
    const is_build = std.mem.eql(u8, cmd, "build");
    const is_check = std.mem.eql(u8, cmd, "check");
    const is_test = std.mem.eql(u8, cmd, "test");

    if (!is_run and !is_build and !is_check and !is_test) {
        std.debug.print("error: unknown subcommand '{s}'\n", .{cmd});
        printUsage();
        std.process.exit(1);
    }

    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var release = false;
    var warn_implicit_default = false;
    var warn_auto_lock = false;
    var passthrough_args: std.ArrayList([]const u8) = .empty;
    defer passthrough_args.deinit(arena);

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            for (args[i + 1 ..]) |pa| try passthrough_args.append(arena, pa);
            break;
        } else if (std.mem.eql(u8, a, "--release")) {
            release = true;
        } else if (std.mem.eql(u8, a, "--headless")) {
            // Supported flag for headless UI execution
        } else if (std.mem.eql(u8, a, "-Wimplicit-default")) {
            warn_implicit_default = true;
        } else if (std.mem.eql(u8, a, "-Wauto-lock")) {
            warn_auto_lock = true;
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

    // Zero-arg project support via `pkg.toml`!
    if (input_path == null) {
        if (std.Io.Dir.cwd().readFileAlloc(io, "pkg.toml", arena, .unlimited)) |toml_raw| {
            const manifest = try pkg_mod.PkgManifest.parse(arena, toml_raw);
            input_path = manifest.entry;
            if (manifest.warn_implicit_default) warn_implicit_default = true;
            if (manifest.warn_auto_lock) warn_auto_lock = true;
        } else |_| {}
    }

    const file_path = input_path orelse {
        std.debug.print("error: missing input .st file (and no pkg.toml found in current directory)\n", .{});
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

    var res = try compileSourceWithIo(gpa, io, file_path, source, &diags, .{
        .warn_implicit_default = warn_implicit_default,
        .warn_auto_lock = warn_auto_lock,
        .test_mode = is_test,
    });
    defer res.deinit(gpa);
    diags.printAll();

    if (!res.ok) {
        std.process.exit(1);
    }
    const zig_src = res.zig_source.?;

    if (is_check) {
        return;
    }

    const default_bin = if (is_run or is_test)
        ".saint-cache/saint_app"
    else
        try deriveOutputName(arena, file_path);

    const out_bin = output_path orelse default_bin;

    const exit_code = try codegen.buildExecutable(gpa, io, zig_src, .{
        .release = release,
        .target = target,
        .output_path = out_bin,
        .uses_net = res.uses_net,
        .uses_audio = res.uses_audio,
        .uses_ui = res.uses_ui,
        .link_libc = res.link_libc,
        .c_libs = res.c_libs,
    });
    if (exit_code != 0) {
        std.process.exit(exit_code);
    }

    if (is_run or is_test) {
        const exec_path = if (std.mem.indexOfScalar(u8, out_bin, '/') != null)
            out_bin
        else
            try std.fmt.allocPrint(arena, "./{s}", .{out_bin});

        var run_argv: std.ArrayList([]const u8) = .empty;
        defer run_argv.deinit(arena);
        try run_argv.append(arena, exec_path);
        for (passthrough_args.items) |pa| try run_argv.append(arena, pa);

        var child = try std.process.spawn(io, .{
            .argv = run_argv.items,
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
        \\SaintLang Compiler (saint v0.3.0 - Milestone 3)
        \\
        \\Usage:
        \\  saint new <name> [--cli | --app | --lib]
        \\  saint add <name> --path <dir> | --git <url>
        \\  saint test [file.st]
        \\  saint run [file.st] [--release] [--headless] [-Wimplicit-default] [-Wauto-lock] [-- args...]
        \\  saint build [file.st] [-o <out>] [--release] [--target <triple>] [-Wimplicit-default] [-Wauto-lock]
        \\  saint check [file.st] [-Wimplicit-default] [-Wauto-lock]
        \\
    , .{});
}

// =============================================================================
// Unit Tests (M1 + M2 + M3)
// =============================================================================

test {
    _ = @import("lexer.zig");
    _ = @import("parser.zig");
    _ = @import("mvs.zig");
    _ = @import("pkg.zig");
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
    var res = try compileSource(gpa, "disjoint.st", src, &diags, .{});
    defer res.deinit(gpa);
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
        var res = try compileSource(gpa, "dyn_idx.st", src, &diags, .{});
        defer res.deinit(gpa);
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
        var res = try compileSource(gpa, "let_inout.st", src, &diags, .{});
        defer res.deinit(gpa);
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
        var res = try compileSource(gpa, "branch_move.st", src, &diags, .{});
        defer res.deinit(gpa);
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
        var res = try compileSource(gpa, "reassign.st", src, &diags, .{});
        defer res.deinit(gpa);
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
            \\    let type = 1
            \\}
        ;
        var res = try compileSource(gpa, "reserved.st", src, &diags, .{});
        defer res.deinit(gpa);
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
        var res = try compileSource(gpa, "implicit_default.st", src, &diags, .{ .warn_implicit_default = true });
        defer res.deinit(gpa);
        try std.testing.expect(res.ok);
        try std.testing.expect(diags.warning_count > 0);
    }
}

test "M2 & M3 DCE: pure CLI binary strips UI, SDL3, audio, net, bg runtime, and unused fns" {
    const gpa = std.testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();

    const src =
        \\fn unused_helper() -> int { return 999 }
        \\fn main() { print("slim") }
    ;
    var res = try compileSource(gpa, "dce.st", src, &diags, .{});
    defer res.deinit(gpa);
    try std.testing.expect(res.ok);
    try std.testing.expect(!res.uses_ui);
    try std.testing.expect(!res.uses_net);
    try std.testing.expect(!res.uses_audio);
    try std.testing.expect(!res.link_libc);
    const z = res.zig_source.?;
    try std.testing.expect(std.mem.indexOf(u8, z, "unused_helper") == null);
    try std.testing.expect(std.mem.indexOf(u8, z, "initBgRuntime") == null);
    try std.testing.expect(std.mem.indexOf(u8, z, "saint_ui") == null);
    try std.testing.expect(std.mem.indexOf(u8, z, "saint_net") == null);
    try std.testing.expect(std.mem.indexOf(u8, z, "saint_audio") == null);
    try std.testing.expect(std.mem.indexOf(u8, z, "SDL3") == null);
}

test "M2: -Wauto-lock warns on shared mutated struct in parallel" {
    const gpa = std.testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();

    const src =
        \\struct Stats {
        \\    total: int
        \\}
        \\fn main() {
        \\    var stats = Stats { total: 0 }
        \\    var nums: List<int> = [1, 2, 3]
        \\    parallel for inout x in nums {
        \\        stats.total += x
        \\    }
        \\    print(stats.total)
        \\}
    ;
    var res = try compileSource(gpa, "autolock.st", src, &diags, .{ .warn_auto_lock = true });
    defer res.deinit(gpa);
    try std.testing.expect(res.ok);
    try std.testing.expect(diags.warning_count > 0);
}

test "M2: Scratch arena escape check rejects escaping scratch string without .to_owned()" {
    const gpa = std.testing.allocator;
    {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        const src =
            \\fn main() {
            \\    var saved = ""
            \\    var name = "world"
            \\    react {
            \\        saved = "hello " + name
            \\    }
            \\    print(saved)
            \\}
        ;
        var res = try compileSource(gpa, "escape_fail.st", src, &diags, .{});
        defer res.deinit(gpa);
        try std.testing.expect(!res.ok);
    }
    {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        const src =
            \\fn main() {
            \\    var saved = ""
            \\    var name = "world"
            \\    react {
            \\        saved = ("hello " + name).to_owned()
            \\    }
            \\    print(saved)
            \\}
        ;
        var res = try compileSource(gpa, "escape_ok.st", src, &diags, .{});
        defer res.deinit(gpa);
        try std.testing.expect(res.ok);
    }
}

test "M3: unkeyed for loop inside view block is rejected" {
    const gpa = std.testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();

    const src =
        \\fn main() {
        \\    let items: List<string> = ["a", "b"]
        \\    window("Test", 400, 300) {
        \\        view {
        \\            for item in items {
        \\                label(item)
        \\            }
        \\        }
        \\    }
        \\}
    ;
    var res = try compileSource(gpa, "unkeyed_view.st", src, &diags, .{});
    defer res.deinit(gpa);
    try std.testing.expect(!res.ok);
}
