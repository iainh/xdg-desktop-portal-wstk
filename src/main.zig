const std = @import("std");
const c = @import("c");
const wstk = @import("wstk");
const Palette = wstk.ui.Palette;
const Chooser = @import("chooser.zig");

const bus_name = "org.freedesktop.impl.portal.desktop.wstk";
const appearance = "org.freedesktop.appearance";
const keys = [_][:0]const u8{ "color-scheme", "contrast", "accent-color" };

const Settings = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    portal: *c.Settings,
    accent: Palette.Accent,

    fn value(s: *Settings, key: []const u8) ?*c.GVariant {
        if (std.mem.eql(u8, key, "accent-color")) {
            const rgb = Palette.withAccent(s.accent).accent_bottom;
            return c.g_variant_new("(ddd)", channel(rgb.r), channel(rgb.g), channel(rgb.b));
        }
        // WayStep has no preference for colour scheme or contrast.
        return c.g_variant_new_uint32(0);
    }

    fn channel(n: u8) f64 {
        return @as(f64, @floatFromInt(n)) / 255;
    }

    fn read(portal: *c.Settings, call: *c.GDBusMethodInvocation, namespace: [*:0]const u8, key: [*:0]const u8, s: *Settings) callconv(.c) c_int {
        if (std.mem.eql(u8, std.mem.span(namespace), appearance)) {
            for (keys) |k| {
                if (std.mem.eql(u8, std.mem.span(key), k)) {
                    c.settings_complete_read(portal, call, c.g_variant_new_variant(s.value(k)));
                    return 1;
                }
            }
        }
        c.g_dbus_method_invocation_return_dbus_error(call, "org.freedesktop.portal.Error.NotFound", "Unknown setting");
        return 1;
    }

    fn matches(filters: [*:null]const ?[*:0]const u8) bool {
        for (std.mem.span(filters)) |filter| {
            const pattern = std.mem.span(filter.?);
            if (pattern.len == 0 or std.mem.eql(u8, pattern, appearance)) return true;
            if (pattern[pattern.len - 1] == '*' and std.mem.startsWith(u8, appearance, pattern[0 .. pattern.len - 1])) return true;
        }
        return filters[0] == null;
    }

    fn readAll(portal: *c.Settings, call: *c.GDBusMethodInvocation, filters: [*:null]const ?[*:0]const u8, s: *Settings) callconv(.c) c_int {
        var result: c.GVariantBuilder = undefined;
        c.g_variant_builder_init(&result, @ptrCast("a{sa{sv}}"));
        if (matches(filters)) {
            var values: c.GVariantBuilder = undefined;
            c.g_variant_builder_init(&values, @ptrCast("a{sv}"));
            for (keys) |key| c.g_variant_builder_add(&values, "{sv}", key.ptr, s.value(key));
            c.g_variant_builder_add(&result, "{sa{sv}}", appearance, &values);
        }
        c.settings_complete_read_all(portal, call, c.g_variant_builder_end(&result));
        return 1;
    }

    fn changed(_: *c.GFileMonitor, _: *c.GFile, _: ?*c.GFile, event: c.GFileMonitorEvent, s: *Settings) callconv(.c) void {
        if (event == c.G_FILE_MONITOR_EVENT_CHANGED) return; // Wait for the write to finish.
        const accent = wstk.ui.readAccent(std.heap.c_allocator, s.io, s.env);
        if (accent == s.accent) return;
        s.accent = accent;
        const v = c.g_variant_ref_sink(c.g_variant_new_variant(s.value("accent-color")));
        defer c.g_variant_unref(v);
        c.settings_emit_setting_changed(s.portal, appearance, "accent-color", v);
    }
};

// Poll GIO's sources alongside Wayland, including while several requests are open.
const Loop = struct {
    main: *c.GMainLoop,
    context: *c.GMainContext,
    display: ?*wstk.client.Display = null,
    priority: c_int = 0,
    fds: std.ArrayList(c.GPollFD) = .empty,

    fn prepare(ctx: *anyopaque, timeout: *i32) []const c.struct_pollfd {
        const l: *Loop = @ptrCast(@alignCast(ctx));
        const ready = c.g_main_context_prepare(l.context, &l.priority);
        while (true) {
            var wait: c_int = -1;
            const n: usize = @intCast(c.g_main_context_query(l.context, l.priority, &wait, l.fds.items.ptr, @intCast(l.fds.capacity)));
            if (n > l.fds.capacity) {
                l.fds.ensureTotalCapacity(std.heap.c_allocator, n) catch @panic("out of memory");
                continue;
            }
            l.fds.items.len = n;
            timeout.* = if (ready != 0) 0 else wait;
            return @ptrCast(l.fds.items);
        }
    }

    fn dispatch(ctx: *anyopaque, fds: []const c.struct_pollfd) void {
        const l: *Loop = @ptrCast(@alignCast(ctx));
        for (l.fds.items, 0..) |*fd, i| fd.revents = if (i < fds.len) @bitCast(fds[i].revents) else 0;
        if (c.g_main_context_check(l.context, l.priority, l.fds.items.ptr, @intCast(l.fds.items.len)) != 0)
            c.g_main_context_dispatch(l.context);
    }

    fn lost(_: ?*c.GDBusConnection, _: [*:0]const u8, l: *Loop) callconv(.c) void {
        if (l.display) |d| d.quit() else c.g_main_loop_quit(l.main);
    }
};

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const arena = init.arena.allocator();
    const path = try wstk.xdg_paths.userDefaultsPath(arena, env, wstk.gnustep_paths.homeDir(env), "Global");
    const file = c.g_file_new_for_path(try arena.dupeSentinel(u8, path, 0));
    defer c.g_object_unref(file);
    const monitor = c.g_file_monitor_file(file, c.G_FILE_MONITOR_NONE, null, null) orelse return error.MonitorFailed;
    defer c.g_object_unref(monitor);

    const portal = c.settings_skeleton_new().?;
    defer c.g_object_unref(portal);
    var settings: Settings = .{ .io = init.io, .env = env, .portal = portal, .accent = wstk.ui.readAccent(arena, init.io, env) };
    c.settings_set_version(portal, 1);
    _ = c.g_signal_connect_data(portal, "handle-read", @ptrCast(&Settings.read), &settings, null, 0);
    _ = c.g_signal_connect_data(portal, "handle-read-all", @ptrCast(&Settings.readAll), &settings, null, 0);
    _ = c.g_signal_connect_data(monitor, "changed", @ptrCast(&Settings.changed), &settings, null, 0);

    const bus = c.g_bus_get_sync(c.G_BUS_TYPE_SESSION, null, null) orelse return error.NoSessionBus;
    defer c.g_object_unref(bus);
    const skeleton: *c.GDBusInterfaceSkeleton = @ptrCast(@alignCast(portal));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    defer c.g_dbus_interface_skeleton_unexport(skeleton);
    var loop: Loop = .{ .main = c.g_main_loop_new(null, 0).?, .context = c.g_main_context_default().? };
    defer c.g_main_loop_unref(loop.main);
    defer loop.fds.deinit(std.heap.c_allocator);
    var chooser: Chooser = .{ .io = init.io, .env = env, .loop = loop.main };
    const files = try chooser.exportPortal(bus);
    defer c.g_object_unref(files);
    defer c.g_dbus_interface_skeleton_unexport(files);
    const apps = try chooser.exportApps(bus);
    defer c.g_object_unref(apps);
    defer c.g_dbus_interface_skeleton_unexport(apps);
    const access = try chooser.exportAccess(bus);
    defer c.g_object_unref(access);
    defer c.g_dbus_interface_skeleton_unexport(access);
    const account = try chooser.exportAccount(bus);
    defer c.g_object_unref(account);
    defer c.g_dbus_interface_skeleton_unexport(account);
    const email = try @import("email.zig").exportPortal(bus);
    defer c.g_object_unref(email);
    defer c.g_dbus_interface_skeleton_unexport(email);
    const launcher = try chooser.exportLauncher(bus);
    defer c.g_object_unref(launcher);
    defer c.g_dbus_interface_skeleton_unexport(launcher);
    const notification = try @import("notification.zig").exportPortal(bus);
    defer c.g_object_unref(notification);
    defer c.g_dbus_interface_skeleton_unexport(notification);
    const inhibit = try @import("inhibit.zig").exportPortal(bus);
    defer c.g_object_unref(inhibit);
    defer c.g_dbus_interface_skeleton_unexport(inhibit);
    const print = try @import("print.zig").exportPortal(&chooser, bus);
    defer c.g_object_unref(print);
    defer c.g_dbus_interface_skeleton_unexport(print);
    const owner = c.g_bus_own_name_on_connection(bus, bus_name, c.G_BUS_NAME_OWNER_FLAGS_DO_NOT_QUEUE, null, @ptrCast(&Loop.lost), &loop, null);
    defer c.g_bus_unown_name(owner);
    // Settings works without a display. Connect only for the first dialog.
    c.g_main_loop_run(loop.main);
    if (chooser.display) |display| {
        loop.display = display;
        if (c.g_main_context_acquire(loop.context) == 0) return error.ContextBusy;
        defer c.g_main_context_release(loop.context);
        display.setHook(.{ .ctx = &loop, .prepare = Loop.prepare, .dispatch = Loop.dispatch });
        display.run();
        return error.DisplayClosed;
    }
    return error.BusNameLost;
}
