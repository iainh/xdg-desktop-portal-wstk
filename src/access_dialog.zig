const std = @import("std");
const c = @import("c");
const wstk = @import("wstk");
const ui = wstk.ui;
const Options = @import("options.zig");
const Request = @import("chooser.zig").Request;
const Dialog = @This();
const gpa = std.heap.c_allocator;

pub const Prompt = struct { app: []const u8, title: []const u8, subtitle: []const u8, body: []const u8 };

request: *Request,
window: *wstk.client.Surface = undefined,
u: ui.Context,
prompt: Prompt,
icon: ?*wstk.raster.Image = null,
choices: []Options.Choice,
deny: []const u8,
grant: []const u8,
top: usize = 0,
// Deny, Grant, then one tab stop per choice group.
focus: usize = 0,
reveal_focus: bool = false,

pub fn init(d: *Dialog, request: *Request, config: ui.FontConfig, accent: ui.Palette.Accent, prompt: Prompt) !void {
    const a = request.arena.allocator();
    const chooser = request.chooser;
    const opts = request.options;
    d.* = .{
        .request = request,
        .prompt = .{ .app = try a.dupe(u8, prompt.app), .title = try a.dupe(u8, prompt.title), .subtitle = try a.dupe(u8, prompt.subtitle), .body = try a.dupe(u8, prompt.body) },
        .choices = try Options.parseChoices(a, opts),
        .deny = try Options.buttonLabel(a, opts, "deny_label", "Deny Access"),
        .grant = try Options.buttonLabel(a, opts, "grant_label", "Grant Access"),
        .u = try ui.Context.init(gpa, &chooser.fonts.?, config),
    };
    errdefer d.u.deinit();
    d.u.theme.palette = .withAccent(accent);
    const name = Options.string(opts, "icon");
    if (name.len > 0 and std.mem.indexOfScalar(u8, name, '/') == null) {
        const home = wstk.gnustep_paths.homeDir(chooser.env);
        const theme = wstk.icon_theme.userTheme(a, chooser.io, chooser.env, home) catch "Adwaita";
        var icons = wstk.icon_theme.Lookup.init(gpa, chooser.io, chooser.env, home, theme, &.{"Adwaita"});
        defer icons.deinit();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (icons.find(name, 48, &buf)) |path| d.icon = wstk.raster.loadImage(gpa, path, .{ .svg_size = 48 }) catch null;
    }
    errdefer if (d.icon) |img| img.release();
    const handler: wstk.client.Handler = .{ .ctx = d, .ui = &d.u, .paint = paint, .input = input, .close = cancel };
    const width = std.math.clamp(d.u.buttonWidth(d.deny, 96) + d.u.buttonWidth(d.grant, 96) + 48, 460, 720);
    const height = std.math.clamp(d.content(.{ .w = width - 32 }, false), 64, 410) + 46 + d.u.theme.metrics.button_height;
    d.window = try chooser.display.?.window(handler, "Access Request", "xdg-desktop-portal-wstk", width, height);
    d.window.setMinSize(340, 110 + d.u.theme.metrics.button_height);
}

pub fn deinit(d: *Dialog) void {
    d.window.destroy();
    if (d.icon) |img| img.release();
    d.u.deinit();
}

fn content(d: *Dialog, area: ui.Rect, draw: bool) i32 {
    const u = &d.u;
    var r = area;
    if (d.icon) |img| {
        if (draw) u.image(img, .{ .x = r.x, .y = r.y, .w = 40, .h = 40 });
        r.x += 52;
        r.w -= 52;
    }
    const p = d.prompt;
    for ([_][]const u8{ p.title, p.app, p.subtitle, p.body }, 0..) |text, i| {
        if (text.len == 0) continue;
        const font = switch (i) {
            0 => u.theme.fonts.bold,
            1 => u.theme.small,
            else => u.theme.fonts.normal,
        };
        r.h = u.wrapHeight(font, r.w, text);
        if (draw) u.label(r, text, .{ .wrap = true, .font = font, .color = if (i == 1) u.theme.palette.secondary else null });
        r.y += r.h + (if (i == 0 and p.app.len > 0) @as(i32, 2) else 10);
    }
    var index: usize = 0;
    for (d.choices, 0..) |*ch, i| {
        const toggle = ch.labels.len == 0;
        if (!toggle) {
            r.h = u.wrapHeight(null, r.w, ch.label);
            if (draw) u.label(r, ch.label, .{ .wrap = true });
            r.y += r.h + 3;
        }
        for (0..@max(1, ch.labels.len)) |j| {
            const text = if (toggle) ch.label else ch.labels[j];
            r.h = @max(u.theme.metrics.button_height, u.wrapHeight(null, r.w - u.theme.metrics.button_height, text) + 6);
            const focused = d.focus == i + 2 and (toggle or ch.selected == j);
            if (!draw and focused and d.reveal_focus and area.h > 0) {
                const step = u.theme.metrics.row_height;
                const offset = r.y - area.y;
                const first: usize = @intCast(@divTrunc(@max(0, offset + r.h - area.h) + step - 1, step));
                const last: usize = @intCast(@divTrunc(offset, step));
                d.top = @min(last, @max(d.top, first));
            }
            if (draw) {
                if (focused) u.relief(r, .groove);
                const id = ui.Id.of("choice", index);
                if (toggle) {
                    if (u.checkBox(id, r, text, &ch.checked)) d.focus = i + 2;
                } else if (u.radio(id, r, text, ch.selected == j)) {
                    ch.selected = j;
                    d.focus = i + 2;
                }
            }
            index += 1;
            r.y += r.h;
        }
        r.y += 6;
    }
    return @max(40, r.y - area.y);
}

const Action = enum { none, deny, grant };

fn pass(d: *Dialog) Action {
    const u = &d.u;
    const w = d.window.width;
    const h = d.window.height;
    const bh = u.theme.metrics.button_height;
    const y = h - 16 - bh;
    u.fill(.{ .w = w, .h = h }, u.theme.palette.gray);
    const area: ui.Rect = .{ .x = 16, .y = 16, .w = w - 32, .h = y - 30 };
    var height = d.content(area, false);
    if (height > area.h) height = d.content(.{ .w = area.w - ui.scroller_width - 4, .h = area.h }, false);
    d.reveal_focus = false;
    const scroll = u.beginScroll(.of("prompt", 0), area, height, &d.top);
    _ = d.content(scroll.content, true);
    u.endScroll(scroll);
    const limit = @divTrunc(w - 44, 2);
    const gw = @min(limit, u.buttonWidth(d.grant, 96));
    const dw = @min(limit, u.buttonWidth(d.deny, 96));
    if (u.button(.of("deny", 0), .{ .x = w - 28 - gw - dw, .y = y, .w = dw, .h = bh }, d.deny, .{ .default = d.focus == 0 })) return .deny;
    if (u.button(.of("grant", 0), .{ .x = w - 16 - gw, .y = y, .w = gw, .h = bh }, d.grant, .{ .default = d.focus == 1 })) return .grant;
    return .none;
}

fn paint(ctx: *anyopaque, pt: *ui.Paint) ?ui.Rect {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    d.u.begin(.none, pt.surface());
    _ = d.pass();
    d.u.end();
    d.u.changed = false;
    return null;
}

fn cancel(ctx: *anyopaque) void {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    d.request.finish(null);
}

fn allow(d: *Dialog) void {
    var dict: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&dict, @ptrCast("a{sv}"));
    if (c.g_variant_lookup_value(d.request.options, "choices", @ptrCast("a(ssa(ss)s)"))) |choices| {
        c.g_variant_unref(choices);
        Options.addChoices(&dict, d.choices);
    }
    d.request.finish(c.g_variant_builder_end(&dict));
}

fn input(ctx: *anyopaque, ev: wstk.client.Input) void {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    const event = wstk.client.uiEvent(&d.u, ev) orelse return;
    if (event == .key) {
        const key = event.key.key;
        if (key == .escape) return cancel(ctx);
        const activate = key == .enter or (key == .char and key.char == ' ');
        if (key == .tab) {
            const n = d.choices.len + 2;
            d.focus = (d.focus + (if (event.key.mods.shift) n - 1 else 1)) % n;
        } else if (d.focus < 2) {
            if (activate) return if (d.focus == 0) cancel(ctx) else d.allow();
            if (key == .up) d.top -|= 1;
            if (key == .down) d.top += 1;
        } else {
            const ch = &d.choices[d.focus - 2];
            const n = ch.labels.len;
            if (n == 0) {
                if (activate) ch.checked = !ch.checked;
            } else if (key == .up or key == .left) {
                ch.selected = (ch.selected + n - 1) % n;
            } else if (key == .down or key == .right) {
                ch.selected = (ch.selected + 1) % n;
            }
        }
        d.reveal_focus = d.focus >= 2;
        return d.window.redraw();
    }
    d.u.begin(event, null);
    const action = d.pass();
    d.u.end();
    d.window.redrawAfter(&d.u, event);
    switch (action) {
        .none => {},
        .deny => cancel(ctx),
        .grant => d.allow(),
    }
}
