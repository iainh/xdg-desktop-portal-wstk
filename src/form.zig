const std = @import("std");
const c = @import("c");
const wstk = @import("wstk");
const ui = wstk.ui;
const Options = @import("options.zig");
const Request = @import("chooser.zig").Request;
const files = @import("dialog.zig");
const Form = @This();
const gpa = std.heap.c_allocator;
const cancel_id = ui.Id.of("cancel", 0);
const accept_id = ui.Id.of("accept", 0);
pub const Prompt = struct { app: []const u8, name: []const u8 = "", icon: ?*c.GVariant = null };

request: *Request,
window: *wstk.client.Surface = undefined,
u: ui.Context,
app: []const u8,
reason: []const u8,
fields: [3]ui.TextField,
image: ?*wstk.raster.Image = null,
top: usize = 0,
launcher: ?*c.GVariant = null,
editable: bool = true,
heading: []const u8 = "Share your account information?",

pub fn init(d: *Form, request: *Request, config: ui.FontConfig, accent: ui.Palette.Accent, prompt: Prompt) !void {
    const a = request.arena.allocator();
    const display = request.chooser.display.?;
    const id = try a.dupe(u8, if (prompt.app.len == 0) "An application" else prompt.app);
    const u = try ui.Context.init(gpa, &request.chooser.fonts.?, config);
    var field = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height });
    field.editing = .standard;
    d.* = .{ .request = request, .app = id, .reason = Options.string(request.options, "reason"), .u = u, .fields = @splat(field) };
    errdefer d.release();
    d.u.theme.palette = .withAccent(accent);
    d.u.clipboard = .{ .ctx = display, .set = files.copy, .request = files.paste };
    d.u.focus = cancel_id;
    if (prompt.icon) |icon| {
        var kind: u32 = 1;
        _ = c.g_variant_lookup(request.options, "launcher_type", "u", &kind);
        d.reason = if (kind == 2) Options.string(request.options, "target") else "";
        if (kind != 1 and (kind != 2 or d.reason.len == 0)) return error.InvalidLauncher;
        d.heading = if (kind == 2) "Install this web application?" else "Install this application launcher?";
        d.editable = Options.boolean(request.options, "editable_name", true);
        try d.fields[0].setText(gpa, prompt.name);
        // Decode only serialized bytes. A file icon would let the caller probe local files.
        const serialized = c.g_variant_get_variant(icon);
        defer c.g_variant_unref(serialized);
        if (c.g_variant_is_of_type(serialized, @ptrCast("(sv)")) == 0) return error.InvalidIcon;
        var tag: [*:0]const u8 = undefined;
        var data: *c.GVariant = undefined;
        c.g_variant_get(serialized, "(&sv)", &tag, &data);
        defer c.g_variant_unref(data);
        if (!std.mem.eql(u8, std.mem.span(tag), "bytes") or c.g_variant_is_of_type(data, @ptrCast("ay")) == 0) return error.InvalidIcon;
        var len: usize = 0;
        const bytes: [*]const u8 = @ptrCast(c.g_variant_get_fixed_array(data, &len, 1) orelse return error.InvalidIcon);
        d.image = try wstk.raster.decodeImage(gpa, bytes[0..len], .{ .svg_size = 64 });
        d.launcher = c.g_variant_ref(icon);
    } else try d.account();
    const handler: wstk.client.Handler = .{ .ctx = d, .ui = &d.u, .paint = paint, .input = input, .close = cancel };
    const width = std.math.clamp(u.textWidth(null, d.fields[2].text.items) + 144, 480, 680);
    const height = @min(200, d.header(.{ .w = width - 32 }, false)) + d.controlsHeight();
    d.window = try display.window(handler, if (d.launcher != null) "Install Launcher" else "Account Information", "xdg-desktop-portal-wstk", width, height);
    d.window.setMinSize(380, 64 + d.controlsHeight());
}

fn account(d: *Form) !void {
    const a = d.request.arena.allocator();
    const props = accountProperties();
    defer if (props) |v| c.g_variant_unref(v);
    const login = if (props) |v| Options.string(v, "UserName") else "";
    const name = if (props) |v| Options.string(v, "RealName") else "";
    const icon = if (props) |v| Options.string(v, "IconFile") else "";
    try d.fields[0].setText(gpa, if (login.len > 0) login else std.mem.span(c.g_get_user_name()));
    try d.fields[1].setText(gpa, if (name.len > 0) name else std.mem.span(c.g_get_real_name()));
    const home = wstk.gnustep_paths.homeDir(d.request.chooser.env);
    const path = if (icon.len > 0) icon else try std.fmt.allocPrintSentinel(a, "{s}/.face", .{home}, 0);
    if (c.g_file_test(path.ptr, c.G_FILE_TEST_IS_REGULAR) != 0) {
        try d.fields[2].setText(gpa, path);
        d.updateImage();
        if (d.image == null) try d.fields[2].setText(gpa, "");
    }
}

fn accountProperties() ?*c.GVariant {
    const bus = c.g_bus_get_sync(c.G_BUS_TYPE_SYSTEM, null, null) orelse return null;
    defer c.g_object_unref(bus);
    var buf: [96]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "/org/freedesktop/Accounts/User{d}", .{c.getuid()}, 0) catch return null;
    const reply = c.g_dbus_connection_call_sync(bus, "org.freedesktop.Accounts", path.ptr, "org.freedesktop.DBus.Properties", "GetAll", c.g_variant_new("(s)", "org.freedesktop.Accounts.User"), @ptrCast("(a{sv})"), 0, 1000, null, null) orelse return null;
    defer c.g_variant_unref(reply);
    return c.g_variant_get_child_value(reply, 0);
}

fn updateImage(d: *Form) void {
    if (d.image) |img| img.release();
    d.image = null;
    const text = d.fields[2].text.items;
    if (!std.fs.path.isAbsolute(text)) return;
    const path = gpa.dupeSentinel(u8, text, 0) catch return;
    defer gpa.free(path);
    if (c.g_file_test(path.ptr, c.G_FILE_TEST_IS_REGULAR) == 0) return;
    d.image = wstk.raster.loadImage(gpa, path, .{ .svg_size = 64 }) catch null;
}

fn release(d: *Form) void {
    if (d.launcher) |icon| c.g_variant_unref(icon);
    if (d.image) |img| img.release();
    for (&d.fields) |*f| f.deinit(gpa);
    d.u.deinit();
}

pub fn deinit(d: *Form) void {
    d.window.destroy();
    d.release();
}

fn header(d: *Form, area: ui.Rect, draw: bool) i32 {
    const u = &d.u;
    var r = area;
    if (d.image) |img| {
        if (draw) u.image(img, .{ .x = r.x, .y = r.y, .w = 56, .h = 56 });
        r.x += 68;
        r.w -= 68;
    }
    for ([_][]const u8{ d.heading, d.app, d.reason }, 0..) |text, i| {
        if (text.len == 0) continue;
        const font = switch (i) {
            0 => u.theme.fonts.bold,
            1 => u.theme.small,
            else => u.theme.fonts.normal,
        };
        r.h = u.wrapHeight(font, r.w, text);
        if (draw) u.label(r, text, .{ .wrap = true, .font = font, .color = if (i == 1) u.theme.palette.secondary else null });
        r.y += r.h + 6;
    }
    return @max(64, r.y - area.y);
}

fn controlsHeight(d: *Form) i32 {
    const count: i32 = if (d.launcher != null) 1 else 3;
    return 16 + 12 + count * (d.u.theme.metrics.field_height + 8) + 30 + d.u.theme.metrics.button_height + 16;
}

const Action = enum { none, cancel, accept };

fn pass(d: *Form) !Action {
    const u = &d.u;
    const w = d.window.width;
    const h = d.window.height;
    const bh = u.theme.metrics.button_height;
    const fh = u.theme.metrics.field_height;
    u.fill(.{ .w = w, .h = h }, u.theme.palette.gray);
    const area: ui.Rect = .{ .x = 16, .y = 16, .w = w - 32, .h = h - d.controlsHeight() };
    var height = d.header(area, false);
    if (height > area.h) height = d.header(.{ .w = area.w - ui.scroller_width - 4 }, false);
    const scroll = u.beginScroll(.of("header", 0), area, height, &d.top);
    _ = d.header(scroll.content, true);
    u.endScroll(scroll);
    var y = area.y + area.h + 12;
    const installing = d.launcher != null;
    const labels: []const []const u8 = if (installing) &.{"Name"} else &.{ "User ID", "Full name", "Picture" };
    for (labels, 0..) |label, i| {
        u.label(.{ .x = 12, .y = y, .w = 90, .h = fh }, label, .{});
        const edit = try u.textField(.of("field", i), &d.fields[i], .{ .x = 106, .y = y, .w = w - 122, .h = fh }, .{ .enabled = d.editable, .placeholder = if (i == 2) "Optional image path" else null });
        if (i == 2 and edit == .edited) d.updateImage();
        y += fh + 8;
    }
    const valid = if (installing) std.mem.trim(u8, d.fields[0].text.items, " \t\r\n").len != 0 else d.fields[2].text.items.len == 0 or d.image != null;
    const hint = if (installing) (if (valid) "The launcher will appear in your applications menu." else "Enter a launcher name.") else if (valid) "Edits apply only to this request." else "Enter a valid image path or clear the field.";
    u.label(.{ .x = 12, .y = y, .w = w - 24, .h = 22 }, hint, .{ .color = u.theme.palette.secondary });
    y = h - 16 - bh;
    const enter = u.event == .key and u.event.key.key == .enter;
    if (u.button(cancel_id, .{ .x = w - 218, .y = y, .w = 96, .h = bh }, "Cancel", .{ .default = u.focus == cancel_id }) or (enter and u.focus == cancel_id)) return .cancel;
    if (u.button(accept_id, .{ .x = w - 112, .y = y, .w = 96, .h = bh }, if (installing) "Install" else "Share", .{ .default = u.focus == accept_id, .enabled = valid }) or (enter and u.focus == accept_id and valid)) return .accept;
    return .none;
}

fn paint(ctx: *anyopaque, pt: *ui.Paint) ?ui.Rect {
    const d: *Form = @ptrCast(@alignCast(ctx));
    d.u.begin(.none, pt.surface());
    _ = d.pass() catch {};
    d.u.end();
    d.u.changed = false;
    return null;
}

fn cancel(ctx: *anyopaque) void {
    const d: *Form = @ptrCast(@alignCast(ctx));
    if (d.launcher != null) return d.request.finish(null);
    var dict: c.GVariantDict = undefined;
    c.g_variant_dict_init(&dict, null);
    for ([_][*:0]const u8{ "id", "name", "image" }) |key| c.g_variant_dict_insert(&dict, key, "s", "");
    d.request.respond(1, c.g_variant_dict_end(&dict));
}

fn input(ctx: *anyopaque, ev: wstk.client.Input) void {
    const d: *Form = @ptrCast(@alignCast(ctx));
    const event = wstk.client.uiEvent(&d.u, ev) orelse return;
    if (event == .key and event.key.key == .escape) return cancel(ctx);
    if (event == .key and event.key.key == .tab) {
        const all = [_]ui.Id{ cancel_id, accept_id, .of("field", 0), .of("field", 1), .of("field", 2) };
        const count: usize = if (!d.editable) 2 else if (d.launcher != null) 3 else all.len;
        const order = all[0..count];
        const pos = std.mem.indexOfScalar(ui.Id, order, d.u.focus orelse cancel_id) orelse 0;
        const next = (pos + (if (event.key.mods.shift) @as(usize, order.len - 1) else 1)) % order.len;
        d.u.focus = order[next];
        if (next >= 2) d.fields[next - 2].select(0, d.fields[next - 2].text.items.len);
        return d.window.redraw();
    }
    d.u.begin(event, null);
    const action = d.pass() catch .none;
    d.u.end();
    d.window.redrawAfter(&d.u, event);
    switch (action) {
        .none => {},
        .cancel => cancel(ctx),
        .accept => d.submit() catch cancel(ctx),
    }
}

fn submit(d: *Form) !void {
    const a = d.request.arena.allocator();
    var dict: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&dict, @ptrCast("a{sv}"));
    errdefer c.g_variant_builder_clear(&dict);
    if (d.launcher) |icon| {
        const name = try a.dupeSentinel(u8, d.fields[0].text.items, 0);
        c.g_variant_builder_add(&dict, "{sv}", "name", c.g_variant_new_string(name.ptr));
        c.g_variant_builder_add(&dict, "{sv}", "icon", icon);
    } else for ([_][*:0]const u8{ "id", "name", "image" }, d.fields) |key, f| {
        const text = try a.dupeSentinel(u8, f.text.items, 0);
        const uri = if (std.mem.eql(u8, std.mem.span(key), "image") and text.len != 0) c.g_filename_to_uri(text.ptr, null, null) else null;
        defer c.g_free(uri);
        c.g_variant_builder_add(&dict, "{sv}", key, c.g_variant_new_string(if (uri != null) uri else text.ptr));
    }
    d.request.finish(c.g_variant_builder_end(&dict));
}
