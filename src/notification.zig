//! Bridge portal (application, string id) pairs to the notification server's
//! numeric ids. Keep only action data once the server has the image and text.
const std = @import("std");
const c = @import("c");
const raster = @import("wstk").raster;
const string = @import("options.zig").string;
const gpa = std.heap.c_allocator;
const String = [*:0]const u8;
const Variant = *c.GVariant;
const service = "org.freedesktop.Notifications";
const path = "/org/freedesktop/Notifications";

const Action = struct {
    key: String,
    name: String,
    target: ?Variant,

    fn deinit(a: Action) void {
        c.g_free(@constCast(a.key));
        c.g_free(@constCast(a.name));
        if (a.target) |v| c.g_variant_unref(v);
    }
};

const Update = struct {
    data: Variant,
    fds: ?*c.GUnixFDList,

    fn deinit(u: Update) void {
        c.g_variant_unref(u.data);
        if (u.fds) |fds| c.g_object_unref(fds);
    }
};

const Note = struct {
    app: [*:0]u8,
    id: [*:0]u8,
    sender: [*c]u8 = null,
    number: u32 = 0,
    actions: std.ArrayList(Action) = .empty,
    token: [*c]u8 = null,
    sending: bool = false,
    withdrawn: bool = false,
    generation: usize = 0,
    queued: ?Update = null,

    fn clear(n: *Note) void {
        for (n.actions.items) |a| a.deinit();
        n.actions.clearRetainingCapacity();
        c.g_free(n.token);
        n.token = null;
        if (n.queued) |u| u.deinit();
        n.queued = null;
    }

    fn destroy(n: *Note) void {
        n.clear();
        n.actions.deinit(gpa);
        c.g_free(n.app);
        c.g_free(n.id);
        c.g_free(n.sender);
        gpa.destroy(n);
    }

    fn addAction(n: *Note, builder: *c.GVariantBuilder, data: Variant, default: bool) void {
        const name = string(data, if (default) "default-action" else "action");
        const label = if (default) "" else string(data, "label");
        if (name.len == 0 or (!default and label.len == 0)) return;
        const target = c.g_variant_lookup_value(data, if (default) "default-action-target" else "target", null);
        // The server echoes keys in broadcast signals. Keep private action
        // targets here, and reserve 'default' for clicks on the notification.
        const key = if (default) c.g_strdup("default") else c.g_dbus_generate_guid();
        n.actions.append(gpa, .{ .key = key, .name = c.g_strdup(name.ptr), .target = target }) catch @panic("out of memory");
        c.g_variant_builder_add(builder, "s", key);
        c.g_variant_builder_add(builder, "s", label.ptr);
    }

    fn send(n: *Note, bus: *c.GDBusConnection, data: Variant, fds: ?*c.GUnixFDList) void {
        n.clear();
        var actions: c.GVariantBuilder = undefined;
        c.g_variant_builder_init(&actions, @ptrCast("as"));
        n.addAction(&actions, data, true);
        if (c.g_variant_lookup_value(data, "buttons", @ptrCast("aa{sv}"))) |buttons| {
            defer c.g_variant_unref(buttons);
            for (0..c.g_variant_n_children(buttons)) |i| {
                const button = c.g_variant_get_child_value(buttons, i).?;
                defer c.g_variant_unref(button);
                n.addAction(&actions, button, false);
            }
        }
        var hints: c.GVariantBuilder = undefined;
        c.g_variant_builder_init(&hints, @ptrCast("a{sv}"));
        c.g_variant_builder_add(&hints, "{sv}", "desktop-entry", c.g_variant_new_string(n.app));
        const priority = string(data, "priority");
        const urgency: u8 = if (std.mem.eql(u8, priority, "low")) 0 else if (std.mem.eql(u8, priority, "urgent")) 2 else 1;
        c.g_variant_builder_add(&hints, "{sv}", "urgency", c.g_variant_new_byte(urgency));
        const category = string(data, "category");
        if (category.len != 0) c.g_variant_builder_add(&hints, "{sv}", "category", c.g_variant_new_string(category.ptr));
        if (std.mem.eql(u8, string(data, "sound"), "silent")) c.g_variant_builder_add(&hints, "{sv}", "suppress-sound", c.g_variant_new_boolean(1));
        if (c.g_variant_lookup_value(data, "display-hint", @ptrCast("as"))) |display| {
            defer c.g_variant_unref(display);
            const values = c.g_variant_get_strv(display, null);
            defer c.g_free(@ptrCast(values));
            if (c.g_strv_contains(values, "transient") != 0) c.g_variant_builder_add(&hints, "{sv}", "transient", c.g_variant_new_boolean(1));
            if (n.number != 0 and c.g_strv_contains(values, "show-as-new") != 0) {
                close(bus, n.number);
                n.number = 0;
            }
        }
        const icon = iconName(data, fds, &hints);
        defer c.g_free(icon);
        const body = string(data, "body");
        const fallback = if (body.len == 0) plainText(string(data, "markup-body")) else null;
        defer c.g_free(fallback);
        const params = c.g_variant_new("(susssasa{sv}i)", "", n.number, icon orelse "", string(data, "title").ptr, fallback orelse body.ptr, &actions, &hints, @as(c_int, -1));
        n.generation = generation;
        n.sending = true;
        c.g_dbus_connection_call(bus, service, path, service, "Notify", params, @ptrCast("(u)"), 0, -1, null, @ptrCast(&sent), n);
    }

    fn activate(n: *Note, portal: *c.Notification, bus: *c.GDBusConnection, action: Action) void {
        var platform: c.GVariantBuilder = undefined;
        c.g_variant_builder_init(&platform, @ptrCast("a{sv}"));
        if (n.token != null) {
            c.g_variant_builder_add(&platform, "{sv}", "activation-token", c.g_variant_new_string(n.token));
            c.g_variant_builder_add(&platform, "{sv}", "desktop-startup-id", c.g_variant_new_string(n.token));
        }
        const pdata = c.g_variant_ref_sink(c.g_variant_builder_end(&platform));
        defer c.g_variant_unref(pdata);
        var args: c.GVariantBuilder = undefined;
        c.g_variant_builder_init(&args, @ptrCast("av"));
        if (action.target) |target| c.g_variant_builder_add(&args, "v", target);
        const exported = std.mem.startsWith(u8, std.mem.span(action.name), "app.");
        const object = c.g_strconcat("/", n.app, @as(?String, null));
        defer c.g_free(object);
        _ = c.g_strdelimit(object, ".", '/');
        _ = c.g_strdelimit(object, "-", '_');
        if (c.g_dbus_is_name(n.app) != 0 and c.g_variant_is_object_path(object) != 0) {
            const params = if (exported) c.g_variant_new("(sav@a{sv})", action.name + 4, &args, pdata) else c.g_variant_new("(@a{sv})", pdata);
            c.g_dbus_connection_call(bus, n.app, object, "org.freedesktop.Application", if (exported) "ActivateAction" else "Activate", params, null, 0, -1, null, null, null);
        } else if (exported) c.g_variant_builder_clear(&args);
        if (!exported) {
            c.g_variant_builder_add(&args, "v", pdata);
            const parameters = c.g_variant_new("(sssav)", n.app, n.id, action.name, &args);
            const object_path = c.g_dbus_interface_skeleton_get_object_path(@ptrCast(@alignCast(portal)));
            _ = c.g_dbus_connection_emit_signal(bus, n.sender, object_path, "org.freedesktop.impl.portal.Notification", "ActionInvoked", parameters, null);
        }
    }
};

// WayStep advertises plain bodies only. Keep the text of a markup-only
// notification without showing tags, link destinations or XML escapes.
fn plainText(markup: [:0]const u8) ?[*:0]u8 {
    if (markup.len == 0) return null;
    const parser = c.GMarkupParser{ .text = @ptrCast(&appendText) };
    const text = c.g_string_new(null);
    const context = c.g_markup_parse_context_new(&parser, 0, text, null);
    defer c.g_markup_parse_context_free(context);
    if (c.g_markup_parse_context_parse(context, "<body>", -1, null) == 0 or
        c.g_markup_parse_context_parse(context, markup.ptr, -1, null) == 0 or
        c.g_markup_parse_context_parse(context, "</body>", -1, null) == 0 or
        c.g_markup_parse_context_end_parse(context, null) == 0)
    {
        _ = c.g_string_free(text, 1);
        return null;
    }
    return c.g_string_free(text, 0);
}

fn appendText(_: *c.GMarkupParseContext, bytes: [*]const u8, len: usize, text: *c.GString, _: ?*anyopaque) callconv(.c) void {
    _ = c.g_string_append_len(text, bytes, @intCast(len));
}

fn imageData(hints: *c.GVariantBuilder, bytes: []const u8) void {
    const img = raster.decodeImage(gpa, bytes, .{ .svg_size = 128 }) catch return;
    defer img.release();
    const pixels = img.pixels();
    const array = c.g_variant_new_fixed_array(@ptrCast("y"), pixels.ptr, pixels.len, 1);
    const image = c.g_variant_new("(iiibii@ay)", img.width, img.height, img.width * img.channels(), @as(c_int, @intFromBool(img.hasAlpha())), @as(c_int, 8), img.channels(), array);
    c.g_variant_builder_add(hints, "{sv}", "image-data", image);
}

fn iconName(data: Variant, fds: ?*c.GUnixFDList, hints: *c.GVariantBuilder) ?[*:0]u8 {
    const icon = c.g_variant_lookup_value(data, "icon", null) orelse return null;
    defer c.g_variant_unref(icon);
    if (c.g_variant_is_of_type(icon, @ptrCast("s")) != 0) return c.g_variant_dup_string(icon, null);
    if (c.g_variant_is_of_type(icon, @ptrCast("(sv)")) == 0) return null;
    var kind: String = undefined;
    var value: Variant = undefined;
    c.g_variant_get(icon, "(&sv)", &kind, &value);
    defer c.g_variant_unref(value);
    if (c.g_str_equal(kind, "file") != 0 and c.g_variant_is_of_type(value, @ptrCast("s")) != 0) {
        const file = c.g_file_new_for_uri(c.g_variant_get_string(value, null));
        defer c.g_object_unref(file);
        return c.g_file_get_path(file);
    }
    if (c.g_str_equal(kind, "themed") != 0 and c.g_variant_is_of_type(value, @ptrCast("as")) != 0 and c.g_variant_n_children(value) > 0) {
        const first = c.g_variant_get_child_value(value, 0);
        defer c.g_variant_unref(first);
        return c.g_variant_dup_string(first, null);
    }
    if (c.g_str_equal(kind, "bytes") != 0 and c.g_variant_is_of_type(value, @ptrCast("ay")) != 0) {
        var len: usize = 0;
        const bytes: [*]const u8 = @ptrCast(c.g_variant_get_fixed_array(value, &len, 1) orelse return null);
        imageData(hints, bytes[0..len]);
    } else if (c.g_str_equal(kind, "file-descriptor") != 0 and c.g_variant_is_of_type(value, @ptrCast("h")) != 0) {
        const list = fds orelse return null;
        const index = c.g_variant_get_handle(value);
        if (index < 0 or index >= c.g_unix_fd_list_get_length(list)) return null;
        const fd = c.g_unix_fd_list_get(list, index, null);
        if (fd < 0) return null;
        defer _ = c.close(fd);
        var stat: c.struct_stat = undefined;
        if (c.fstat(fd, &stat) != 0 or stat.st_size <= 0 or stat.st_size > 16 << 20) return null;
        const bytes = gpa.alloc(u8, @intCast(stat.st_size)) catch return null;
        defer gpa.free(bytes);
        if (c.pread(fd, bytes.ptr, bytes.len, 0) == stat.st_size) imageData(hints, bytes);
    }
    return null;
}

// A single portal runs on the GLib main context. Only one Notify per key
// may be in flight: its reply supplies the id for the next update or close.
var notes: std.ArrayList(*Note) = .empty;
var generation: usize = 0;
var owned = false;

// A replacement server can reuse the previous one's ids. Do not act on
// those ids, including delayed replies from the old server.
fn ownerChanged(proxy: *c.GDBusProxy, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    if (owned) {
        generation +%= 1;
        while (notes.items.len > 0) forget(notes.items[notes.items.len - 1]);
    }
    const owner = c.g_dbus_proxy_get_name_owner(proxy);
    defer c.g_free(owner);
    owned = owner != null;
}

fn find(app: String, id: String) ?*Note {
    for (notes.items) |n| if (c.g_str_equal(app, n.app) != 0 and c.g_str_equal(id, n.id) != 0) return n;
    return null;
}

fn forget(n: *Note) void {
    _ = notes.swapRemove(std.mem.indexOfScalar(*Note, notes.items, n).?);
    if (n.sending) {
        n.clear();
        n.withdrawn = true;
    } else n.destroy();
}

fn close(bus: *c.GDBusConnection, number: u32) void {
    if (number != 0) c.g_dbus_connection_call(bus, service, path, service, "CloseNotification", c.g_variant_new("(u)", number), null, 0, -1, null, null, null);
}

fn sent(bus: *c.GDBusConnection, result: *c.GAsyncResult, n: *Note) callconv(.c) void {
    n.sending = false;
    const reply = c.g_dbus_connection_call_finish(bus, result, null);
    if (reply) |v| {
        defer c.g_variant_unref(v);
        c.g_variant_get(v, "(u)", &n.number);
    }
    if (n.withdrawn) {
        if (n.generation == generation) close(bus, n.number);
        n.destroy();
    } else if (n.queued) |u| {
        defer u.deinit();
        n.queued = null;
        n.send(bus, u.data, u.fds);
    } else if (reply == null or n.number == 0) forget(n);
}

fn add(portal: *c.Notification, call: *c.GDBusMethodInvocation, fds: ?*c.GUnixFDList, app: String, id: String, data: Variant, _: ?*anyopaque) callconv(.c) c_int {
    const n = find(app, id) orelse blk: {
        const n = gpa.create(Note) catch @panic("out of memory");
        n.* = .{ .app = c.g_strdup(app), .id = c.g_strdup(id) };
        notes.append(gpa, n) catch @panic("out of memory");
        break :blk n;
    };
    c.g_free(n.sender);
    n.sender = c.g_strdup(c.g_dbus_method_invocation_get_sender(call));
    if (n.sending) {
        if (n.queued) |old| old.deinit();
        if (fds) |list| _ = c.g_object_ref(list);
        n.queued = .{ .data = c.g_variant_ref(data).?, .fds = fds };
    } else n.send(c.g_dbus_method_invocation_get_connection(call).?, data, fds);
    c.notification_complete_add_notification(portal, call, null);
    return 1;
}

fn remove(portal: *c.Notification, call: *c.GDBusMethodInvocation, app: String, id: String, _: ?*anyopaque) callconv(.c) c_int {
    if (find(app, id)) |n| {
        if (!n.sending) close(c.g_dbus_method_invocation_get_connection(call).?, n.number);
        forget(n);
    }
    c.notification_complete_remove_notification(portal, call);
    return 1;
}

fn signal(proxy: *c.GDBusProxy, _: String, member: String, params: Variant, portal: *c.Notification) callconv(.c) void {
    const closed = c.g_str_equal(member, "NotificationClosed") != 0;
    const token = c.g_str_equal(member, "ActivationToken") != 0;
    if (!closed and !token and c.g_str_equal(member, "ActionInvoked") == 0) return;
    if (c.g_variant_is_of_type(params, @ptrCast(if (closed) "(uu)" else "(us)")) == 0) return;
    var number: u32 = 0;
    c.g_variant_get_child(params, 0, "u", &number);
    if (number == 0) return;
    for (notes.items) |n| {
        if (n.sending or n.number != number) continue;
        if (!closed) {
            var key: String = undefined;
            c.g_variant_get_child(params, 1, "&s", &key);
            if (token) {
                c.g_free(n.token);
                n.token = c.g_strdup(key);
                return;
            }
            for (n.actions.items) |a| {
                if (c.g_str_equal(key, a.key) != 0) {
                    n.activate(portal, c.g_dbus_proxy_get_connection(proxy).?, a);
                    break;
                }
            } else return;
        }
        forget(n);
        return;
    }
}

pub fn exportPortal(bus: *c.GDBusConnection) !*c.GDBusInterfaceSkeleton {
    const portal = c.notification_skeleton_new().?;
    errdefer c.g_object_unref(portal);
    c.notification_set_version(portal, 2);
    // FDO capabilities like 'actions' do not imply support for specific
    // portal categories or button purposes, the only advertised options.
    c.notification_set_supported_options(portal, c.g_variant_new_array(@ptrCast("{sv}"), null, 0));
    _ = c.g_signal_connect_data(portal, "handle-add-notification", @ptrCast(&add), null, null, 0);
    _ = c.g_signal_connect_data(portal, "handle-remove-notification", @ptrCast(&remove), null, null, 0);
    const flags = c.G_DBUS_PROXY_FLAGS_DO_NOT_LOAD_PROPERTIES | c.G_DBUS_PROXY_FLAGS_DO_NOT_AUTO_START;
    const proxy = c.g_dbus_proxy_new_sync(bus, flags, null, service, path, service, null, null) orelse return error.ProxyFailed;
    c.g_object_set_data_full(@ptrCast(@alignCast(portal)), "notification-server", proxy, @ptrCast(&c.g_object_unref));
    ownerChanged(proxy, null, null);
    _ = c.g_signal_connect_data(proxy, "notify::g-name-owner", @ptrCast(&ownerChanged), null, null, 0);
    _ = c.g_signal_connect_object(proxy, "g-signal", @ptrCast(&signal), portal, 0);
    const skeleton: *c.GDBusInterfaceSkeleton = @ptrCast(@alignCast(portal));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    return skeleton;
}
