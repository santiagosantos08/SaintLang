const std = @import("std");
const rt = @import("saint_rt.zig");
const SaintString = rt.SaintString;

/// C-ABI compatible Accessibility Node for AccessKit / AT-SPI2 / UIA / NSAccessibility bridging.
pub const A11yNode = struct {
    id: u64,
    role: SaintString,
    label: SaintString,
    value: SaintString,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    focusable: bool,

    pub fn deinit(self: *A11yNode) void {
        self.role.deinit();
        self.label.deinit();
        self.value.deinit();
    }
};

pub const LayoutDir = enum {
    vertical,
    horizontal,
};

pub const WidgetKind = enum {
    panel_begin,
    panel_end,
    label,
    button,
    input,
    slider,
    canvas,
    a11y_custom,
};

pub const WidgetCmd = struct {
    id: u64,
    kind: WidgetKind,
    dir: LayoutDir = .vertical,
    role: SaintString,
    label: SaintString,
    value: SaintString,
    min_w: f32 = 0,
    min_h: f32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    focusable: bool = false,

    pub fn deinit(self: *WidgetCmd) void {
        self.role.deinit();
        self.label.deinit();
        self.value.deinit();
    }
};

var ui_window_w: f32 = 800;
var ui_window_h: f32 = 600;
var ui_layout_total_w: f32 = 0;
var ui_layout_total_h: f32 = 0;
var ui_next_id: u64 = 1;
var ui_headless: bool = true;
var ui_cmds: std.ArrayList(WidgetCmd) = .empty;
var ui_a11y_nodes: std.ArrayList(A11yNode) = .empty;

pub fn beginWindow(title: SaintString, width: i64, height: i64) void {
    _ = title;
    ui_window_w = @floatFromInt(width);
    ui_window_h = @floatFromInt(height);
    ui_headless = true; // Headless renderer active in CI / SAINT_HEADLESS=1; SDL3 GPU hooks here on display targets.
}

pub fn endWindow() void {
    clearCmds();
    clearA11y();
    ui_cmds.deinit(rt.allocator());
    ui_cmds = .empty;
    ui_a11y_nodes.deinit(rt.allocator());
    ui_a11y_nodes = .empty;
}

pub fn beginViewFrame() void {
    clearCmds();
    ui_next_id = 1;
}

/// Executes Pass 1 (Measure) -> Pass 2 (Draw & Resolve Bounds) -> Emit Accessibility Tree.
pub fn endViewFrame() void {
    // Pass 1: Measure pass (bottom-up / intrinsic sizing)
    var cur_dir: LayoutDir = .vertical;
    var total_w: f32 = 0;
    var total_h: f32 = 0;
    for (ui_cmds.items) |*cmd| {
        switch (cmd.kind) {
            .panel_begin => cur_dir = cmd.dir,
            .panel_end => cur_dir = .vertical,
            else => {
                if (cur_dir == .vertical) {
                    total_w = @max(total_w, cmd.min_w);
                    total_h += cmd.min_h + 4.0;
                } else {
                    total_w += cmd.min_w + 4.0;
                    total_h = @max(total_h, cmd.min_h);
                }
            },
        }
    }
    ui_layout_total_w = total_w;
    ui_layout_total_h = total_h;

    // Pass 2: Draw / Layout resolution pass (top-down bounds + A11y tree emission)
    clearA11y();
    var cursor_x: f32 = 8.0;
    var cursor_y: f32 = 8.0;
    cur_dir = .vertical;

    for (ui_cmds.items) |*cmd| {
        switch (cmd.kind) {
            .panel_begin => {
                cur_dir = cmd.dir;
            },
            .panel_end => {
                cur_dir = .vertical;
            },
            else => {
                cmd.x = cursor_x;
                cmd.y = cursor_y;
                cmd.w = @min(cmd.min_w, ui_window_w);
                cmd.h = @min(cmd.min_h, ui_window_h);
                if (cur_dir == .vertical) {
                    cursor_y += cmd.h + 4.0;
                } else {
                    cursor_x += cmd.w + 4.0;
                }
                ui_a11y_nodes.append(rt.allocator(), .{
                    .id = cmd.id,
                    .role = cmd.role.clone(),
                    .label = cmd.label.clone(),
                    .value = cmd.value.clone(),
                    .x = cmd.x,
                    .y = cmd.y,
                    .w = cmd.w,
                    .h = cmd.h,
                    .focusable = cmd.focusable,
                }) catch @panic("OOM");
            },
        }
    }
}

pub fn panel(dir_str: SaintString) void {
    const dir: LayoutDir = if (std.mem.eql(u8, dir_str.data, "horizontal") or std.mem.eql(u8, dir_str.data, "row"))
        .horizontal
    else
        .vertical;
    pushCmd(.{
        .id = nextId(),
        .kind = .panel_begin,
        .dir = dir,
        .role = SaintString.fromLiteral("panel"),
        .label = SaintString.fromLiteral(""),
        .value = SaintString.fromLiteral(""),
    });
}

pub fn end_panel() void {
    pushCmd(.{
        .id = nextId(),
        .kind = .panel_end,
        .role = SaintString.fromLiteral(""),
        .label = SaintString.fromLiteral(""),
        .value = SaintString.fromLiteral(""),
    });
}

pub fn label(text: SaintString) void {
    const w: f32 = @as(f32, @floatFromInt(text.data.len)) * 8.0 + 8.0;
    pushCmd(.{
        .id = nextId(),
        .kind = .label,
        .role = SaintString.fromLiteral("label"),
        .label = text.clone(),
        .value = SaintString.fromLiteral(""),
        .min_w = w,
        .min_h = 20.0,
        .focusable = false,
    });
}

pub fn button(text: SaintString) bool {
    const w: f32 = @as(f32, @floatFromInt(text.data.len)) * 8.0 + 24.0;
    pushCmd(.{
        .id = nextId(),
        .kind = .button,
        .role = SaintString.fromLiteral("button"),
        .label = text.clone(),
        .value = SaintString.fromLiteral(""),
        .min_w = w,
        .min_h = 32.0,
        .focusable = true,
    });
    return false;
}

pub fn input(lbl: SaintString, val: SaintString) SaintString {
    pushCmd(.{
        .id = nextId(),
        .kind = .input,
        .role = SaintString.fromLiteral("text_input"),
        .label = lbl.clone(),
        .value = val.clone(),
        .min_w = 200.0,
        .min_h = 28.0,
        .focusable = true,
    });
    return val.clone();
}

pub fn slider(lbl: SaintString, val: f64, min_v: f64, max_v: f64) f64 {
    _ = min_v;
    _ = max_v;
    const vstr = std.fmt.allocPrint(rt.allocator(), "{d:.2}", .{val}) catch @panic("OOM");
    pushCmd(.{
        .id = nextId(),
        .kind = .slider,
        .role = SaintString.fromLiteral("slider"),
        .label = lbl.clone(),
        .value = SaintString.fromOwned(vstr),
        .min_w = 180.0,
        .min_h = 24.0,
        .focusable = true,
    });
    return val;
}

pub fn canvas(w: f64, h: f64) void {
    pushCmd(.{
        .id = nextId(),
        .kind = .canvas,
        .role = SaintString.fromLiteral("canvas"),
        .label = SaintString.fromLiteral("canvas"),
        .value = SaintString.fromLiteral(""),
        .min_w = @floatCast(w),
        .min_h = @floatCast(h),
        .focusable = false,
    });
}

pub fn emitA11yCustom(role: SaintString, lbl: SaintString) void {
    pushCmd(.{
        .id = nextId(),
        .kind = .a11y_custom,
        .role = role.clone(),
        .label = lbl.clone(),
        .value = SaintString.fromLiteral(""),
        .min_w = 100.0,
        .min_h = 24.0,
        .focusable = true,
    });
}

pub fn a11y_node_count() i64 {
    return @intCast(ui_a11y_nodes.items.len);
}

pub fn a11y_has_node(role: SaintString, lbl: SaintString) bool {
    for (ui_a11y_nodes.items) |n| {
        if (std.mem.eql(u8, n.role.data, role.data) and std.mem.eql(u8, n.label.data, lbl.data)) {
            return true;
        }
    }
    return false;
}

pub fn ui_layout_width() f64 {
    return @floatCast(ui_layout_total_w);
}

pub fn ui_layout_height() f64 {
    return @floatCast(ui_layout_total_h);
}

/// C-ABI bridge hook for AccessKit / AT-SPI2 / UIA consumers.
pub export fn saint_a11y_node_count_c() callconv(.c) u64 {
    return @intCast(ui_a11y_nodes.items.len);
}

fn nextId() u64 {
    const id = ui_next_id;
    ui_next_id += 1;
    return id;
}

fn pushCmd(cmd: WidgetCmd) void {
    ui_cmds.append(rt.allocator(), cmd) catch @panic("OOM");
}

fn clearCmds() void {
    for (ui_cmds.items) |*c| c.deinit();
    ui_cmds.clearRetainingCapacity();
}

fn clearA11y() void {
    for (ui_a11y_nodes.items) |*n| n.deinit();
    ui_a11y_nodes.clearRetainingCapacity();
}
