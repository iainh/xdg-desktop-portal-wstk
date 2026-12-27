const std = @import("std");
const c = @import("c");
const wstk = @import("wstk");
const ui = wstk.ui;
const Options = @import("options.zig");
const Request = @import("chooser.zig").Request;
const Dialog = @This();
const gpa = std.heap.c_allocator;
const String = [*:0]const u8;
const list_id = ui.Id.of("applications", 0);
const search_id = ui.Id.of("search", 0);

request: *Request,
window: *wstk.client.Surface = undefined,
u: ui.Context,
target: []const u8,
software: [*c]u8 = null,
search_failed: bool = false,
icons: wstk.icon_theme.Lookup,
apps: []App = &.{},
list: ui.Context.ListState = .{},
token: ?*c.struct_xdg_activation_token_v1 = null,
timeout: c_uint = 0,

const App = struct {
    id: [:0]const u8,
    info: *c.GDesktopAppInfo,
    icon: ?*wstk.raster.Image,

    fn release(apps: []App) void {
        for (apps) |app| {
            if (app.icon) |img| img.release();
            c.g_object_unref(app.info);
            gpa.free(app.id);
        }
    }
};

pub fn init(d: *Dialog, request: *Request, config: ui.FontConfig, accent: ui.Palette.Accent, choices: []const ?String) !void {
    const chooser = request.chooser;
    const home = wstk.gnustep_paths.homeDir(chooser.env);
    const a = request.arena.allocator();
    const theme = wstk.icon_theme.userTheme(a, chooser.io, chooser.env, home) catch "Adwaita";
    d.* = .{
        .request = request,
        .target = try targetLabel(a, request.options),
        .u = try ui.Context.init(gpa, &chooser.fonts.?, config),
        .icons = .init(gpa, chooser.io, chooser.env, home, theme, &.{"Adwaita"}),
    };
    errdefer d.release();
    d.u.theme.palette = .withAccent(accent);
    d.u.focus = list_id;
    d.software = c.g_find_program_in_path("gnome-software");
    try d.replace(choices);
    const handler: wstk.client.Handler = .{ .ctx = d, .ui = &d.u, .paint = paint, .input = input, .close = cancel };
    d.window = try chooser.display.?.window(handler, "Open With", "xdg-desktop-portal-wstk", 464, 136 + 5 * d.rowHeight());
    d.window.setMinSize(340, 136 + 2 * d.rowHeight());
}

fn targetLabel(a: std.mem.Allocator, options: *c.GVariant) ![]const u8 {
    const name = Options.string(options, "filename");
    if (name.len > 0) return name;
    const uri = Options.string(options, "uri");
    if (uri.len > 0) {
        if (c.g_uri_parse(uri.ptr, c.G_URI_FLAGS_NONE, null)) |parsed| {
            defer c.g_uri_unref(parsed);
            const text = c.g_uri_to_string_partial(parsed, c.G_URI_HIDE_USERINFO | c.G_URI_HIDE_QUERY | c.G_URI_HIDE_FRAGMENT);
            defer c.g_free(text);
            return a.dupe(u8, std.mem.span(text));
        }
    }
    const mime = Options.string(options, "content_type");
    if (mime.len == 0) return "";
    const text = c.g_content_type_get_description(mime.ptr) orelse return mime;
    defer c.g_free(text);
    return a.dupe(u8, std.mem.span(text));
}

fn release(d: *Dialog) void {
    c.g_free(d.software);
    App.release(d.apps);
    gpa.free(d.apps);
    d.icons.deinit();
    d.u.deinit();
}

pub fn deinit(d: *Dialog) void {
    if (d.timeout != 0) _ = c.g_source_remove(d.timeout);
    if (d.token) |token| c.xdg_activation_token_v1_destroy(token);
    d.window.destroy();
    d.release();
}

fn loadIcon(d: *Dialog, info: *c.GDesktopAppInfo) ?*wstk.raster.Image {
    const raw = c.g_desktop_app_info_get_string(info, "Icon");
    defer c.g_free(raw);
    const name = if (raw != null) std.mem.span(raw) else "application-x-executable";
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (std.fs.path.isAbsolute(name)) name else d.icons.find(name, 64, &buf) orelse
        d.icons.find("application-x-executable", 64, &buf) orelse return null;
    return wstk.raster.loadImage(gpa, path, .{ .svg_size = 64 }) catch null;
}

// Updates can contain only newly installed handlers. Re-check desktop files
// while merging so uninstalled applications disappear and selection follows ID.
fn replace(d: *Dialog, choices: []const ?String) !void {
    const preferred = if (d.list.selected) |i| d.apps[i].id else Options.string(d.request.options, "last_choice");
    var next: std.ArrayList(App) = .empty;
    defer next.deinit(gpa);
    errdefer App.release(next.items);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var selected: ?usize = null;
    for (0..d.apps.len + choices.len) |i| {
        const id = if (i < d.apps.len) d.apps[i].id else std.mem.span(choices[i - d.apps.len].?);
        if (id.len == 0 or std.mem.indexOfScalar(u8, id, '/') != null) continue;
        if ((try seen.getOrPut(gpa, id)).found_existing) continue;
        const desktop = try std.fmt.allocPrintSentinel(gpa, "{s}.desktop", .{id}, 0);
        defer gpa.free(desktop);
        const info = c.g_desktop_app_info_new(desktop.ptr) orelse continue;
        errdefer c.g_object_unref(info);
        if (c.g_desktop_app_info_get_is_hidden(info) != 0) {
            c.g_object_unref(info);
            continue;
        }
        if (std.mem.eql(u8, id, preferred)) selected = next.items.len;
        try next.ensureUnusedCapacity(gpa, 1);
        next.appendAssumeCapacity(.{ .id = try gpa.dupeSentinel(u8, id, 0), .info = info, .icon = d.loadIcon(info) });
    }
    const apps = try next.toOwnedSlice(gpa);
    App.release(d.apps);
    gpa.free(d.apps);
    d.apps = apps;
    if (selected == null and apps.len > 0) selected = 0;
    d.list = .{ .selected = selected, .top = selected orelse 0 };
}

pub fn update(d: *Dialog, choices: []const ?String) !void {
    if (d.token != null) return; // The user already confirmed a choice.
    try d.replace(choices);
    if (d.apps.len > 0) d.u.focus = list_id;
    d.window.redraw();
}

fn rowHeight(d: *Dialog) i32 {
    return @max(48, d.u.theme.metrics.line_height + d.u.theme.metrics.small_height + 12);
}

pub fn drawRow(d: *Dialog, u: *ui.Context, row: ui.Context.Row) void {
    const app = d.apps[row.index];
    const name = std.mem.span(c.g_app_info_get_display_name(@ptrCast(app.info)));
    const r = row.rect;
    const mid = @divTrunc(r.h, 2);
    if (app.icon) |icon| u.image(icon, .{ .x = 10, .y = mid - 16, .w = 32, .h = 32 });
    var buf: [256]u8 = undefined;
    const w = r.w - 56;
    u.label(.{ .x = 48, .y = 3, .w = w, .h = mid - 2 }, ui.fit(u.theme.fonts.bold, name, w - 8, &buf), .{ .font = u.theme.fonts.bold });
    u.label(.{ .x = 48, .y = mid, .w = w, .h = mid - 4 }, ui.fit(u.theme.small, app.id, w - 8, &buf), .{ .font = u.theme.small, .color = u.theme.palette.secondary });
}

const Action = enum { none, cancel, open, search };

fn pass(d: *Dialog) Action {
    const u = &d.u;
    const w = d.window.width;
    const h = d.window.height;
    const bh = u.theme.metrics.button_height;
    const bottom = h - 16 - bh;
    const pal = u.theme.palette;
    u.fill(.{ .w = w, .h = h }, pal.gray);
    const has_target = d.target.len != 0;
    u.label(.{ .x = 12, .y = 10, .w = w - 24, .h = bh }, if (has_target) "Choose an application to open:" else "Choose an application", .{});
    var top = 20 + bh;
    if (has_target) {
        var buf: [256]u8 = undefined;
        u.label(.{ .x = 12, .y = 10 + bh, .w = w - 24, .h = bh }, ui.fit(u.theme.fonts.bold, d.target, w - 32, &buf), .{ .font = u.theme.fonts.bold });
        top += bh;
    }
    const area: ui.Rect = .{ .x = 16, .y = top, .w = w - 32, .h = bottom - top - 14 };
    const action = u.list(list_id, area, d.apps.len, &d.list, d, .{ .row_height = d.rowHeight() });
    if (d.apps.len == 0) {
        const search = d.software != null;
        var message = area;
        if (search) message.h -= bh + 8;
        u.label(message, if (d.search_failed) "Could not start Software" else "No applications available", .{ .color = pal.secondary, .alignment = .center });
        if (search) {
            if (u.event == .key and u.event.key.key == .tab) {
                u.focus = if (u.focus == search_id) list_id else search_id;
                u.changed = true;
            }
            const focused = u.focus == search_id;
            if (u.button(search_id, .{ .x = @divTrunc(w - 200, 2), .y = message.y + @divTrunc(message.h, 2) + 16, .w = 200, .h = bh }, "Find More in Software", .{ .default = focused }) or (focused and u.event == .key and u.event.key.key == .enter)) return .search;
        }
    }
    const enabled = d.list.selected != null and d.token == null;
    if (u.button(.of("cancel", 0), .{ .x = w - 210, .y = bottom, .w = 92, .h = bh }, "Cancel", .{})) return .cancel;
    if (u.button(.of("open", 0), .{ .x = w - 108, .y = bottom, .w = 92, .h = bh }, "Open", .{ .enabled = enabled, .default = true }) or (enabled and action.double_clicked)) return .open;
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
    var dict: c.GVariantDict = undefined;
    c.g_variant_dict_init(&dict, null);
    c.g_variant_dict_insert(&dict, "choice", "s", "");
    d.request.respond(1, c.g_variant_dict_end(&dict));
}

fn input(ctx: *anyopaque, ev: wstk.client.Input) void {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    const event = wstk.client.uiEvent(&d.u, ev) orelse return;
    if (event == .key and event.key.key == .escape) return cancel(ctx);
    if (d.token != null) return;
    if (event == .key and event.key.key == .enter and d.u.focus != search_id) return d.accept();
    d.u.begin(event, null);
    const action = d.pass();
    d.u.end();
    d.window.redrawAfter(&d.u, event);
    switch (action) {
        .open => d.accept(),
        .search => {
            const mime = Options.string(d.request.options, "content_type");
            const argument = if (mime.len > 0) c.g_strconcat("--search=", mime.ptr, @as(?String, null)) else c.g_strdup("--mode=overview");
            defer c.g_free(argument);
            const process = c.g_subprocess_new(0, null, d.software, argument, @as(?String, null));
            if (process) |proc| c.g_object_unref(proc);
            d.search_failed = process == null;
            d.window.redraw();
        },
        .cancel => cancel(ctx),
        .none => {},
    }
}

fn accept(d: *Dialog) void {
    const app = d.apps[d.list.selected orelse return];
    const display = d.window.disp;
    const activation = display.activation orelse return d.complete(null);
    const token = c.xdg_activation_v1_get_activation_token(activation) orelse return d.complete(null);
    d.token = token;
    if (display.seat) |seat| c.xdg_activation_token_v1_set_serial(token, display.input_serial, seat);
    c.xdg_activation_token_v1_set_surface(token, d.window.wl);
    c.xdg_activation_token_v1_set_app_id(token, app.id.ptr);
    _ = c.xdg_activation_token_v1_add_listener(token, &listener, d);
    c.xdg_activation_token_v1_commit(token);
    // Activation is optional. A slow compositor must not block OpenURI.
    d.timeout = c.g_timeout_add(1000, @ptrCast(&timedOut), d);
}

const listener: c.struct_xdg_activation_token_v1_listener = .{ .done = activated };

fn activated(ctx: ?*anyopaque, _: ?*c.struct_xdg_activation_token_v1, token: [*c]const u8) callconv(.c) void {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    d.complete(token);
}

fn timedOut(d: *Dialog) callconv(.c) c_int {
    d.timeout = 0;
    d.complete(null);
    return 0;
}

fn complete(d: *Dialog, token: ?String) void {
    var dict: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&dict, @ptrCast("a{sv}"));
    c.g_variant_builder_add(&dict, "{sv}", "choice", c.g_variant_new_string(d.apps[d.list.selected.?].id.ptr));
    if (token) |s| c.g_variant_builder_add(&dict, "{sv}", "activation_token", c.g_variant_new_string(s));
    d.request.finish(c.g_variant_builder_end(&dict));
}
