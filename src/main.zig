const std = @import("std");
const c = @import("c");
const wstk = @import("wstk");
const Palette = wstk.ui.Palette;
const Chooser = @import("chooser.zig");

const bus_name = "org.freedesktop.impl.portal.desktop.wstk";
const appearance = "org.freedesktop.appearance";
const keys = [_][:0]const u8{ "color-scheme", "contrast", "accent-color" };
const fontconfig = "org.gnome.fontconfig";
const desktop = "org.gnome.desktop.interface";
const accessibility = "org.gnome.desktop.a11y.interface";
// Only publish the schemas exposed by the GTK portal, never arbitrary app settings.
const schemas = [_][:0]const u8{
    desktop,
    accessibility,
    "org.gnome.desktop.a11y",
    "org.gnome.desktop.calendar",
    "org.gnome.desktop.input-sources",
    "org.gnome.desktop.peripherals.mouse",
    "org.gnome.desktop.privacy",
    "org.gnome.desktop.sound",
    "org.gnome.desktop.wm.preferences",
    "org.gnome.settings-daemon.plugins.xsettings",
};

const Settings = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    portal: *c.Settings,
    accent: Palette.Accent,
    sources: [schemas.len]?Source = @splat(null),
    serial: i32 = 0,
    monitors: std.ArrayList(*c.GFileMonitor) = .empty,
    timer: c_uint = 0,

    const Source = struct {
        schema: *c.GSettingsSchema,
        settings: *c.GSettings,
    };

    fn watch(s: *Settings) !void {
        if (c.g_settings_schema_source_get_default()) |root| {
            for (schemas, 0..) |name, i| {
                const schema = c.g_settings_schema_source_lookup(root, name.ptr, 1) orelse continue;
                const settings = c.g_settings_new_full(schema, null, null).?;
                s.sources[i] = .{ .schema = schema, .settings = settings };
                _ = c.g_signal_connect_data(settings, "changed", @ptrCast(&settingChanged), s, null, 0);
                // GSettings only sends notifications for keys read after connecting.
                const names = c.g_settings_schema_list_keys(schema);
                defer c.g_strfreev(names);
                for (std.mem.span(names)) |key| c.g_variant_unref(c.g_settings_get_value(settings, key));
            }
        }
        try s.watchFonts();
    }

    fn watchFonts(s: *Settings) !void {
        for (s.monitors.items) |monitor| c.g_object_unref(monitor);
        s.monitors.clearRetainingCapacity();
        for ([_]?*c.FcStrList{ c.FcConfigGetConfigFiles(null), c.FcConfigGetFontDirs(null) }) |maybe_list| {
            const list = maybe_list orelse continue;
            defer c.FcStrListDone(list);
            while (c.FcStrListNext(list)) |path| {
                const file = c.g_file_new_for_path(path);
                defer c.g_object_unref(file);
                const monitor = c.g_file_monitor(file, c.G_FILE_MONITOR_NONE, null, null) orelse continue;
                errdefer c.g_object_unref(monitor);
                try s.monitors.append(std.heap.c_allocator, monitor);
                _ = c.g_signal_connect_data(monitor, "changed", @ptrCast(&fontsChanged), s, null, 0);
            }
        }
    }

    fn fontsChanged(_: *c.GFileMonitor, _: *c.GFile, _: ?*c.GFile, _: c.GFileMonitorEvent, s: *Settings) callconv(.c) void {
        if (s.timer != 0) _ = c.g_source_remove(s.timer);
        s.timer = c.g_timeout_add(500, @ptrCast(&refreshFonts), s);
    }

    fn refreshFonts(s: *Settings) callconv(.c) c_int {
        s.timer = 0;
        if (c.FcConfigUptoDate(null) != 0 or c.FcInitReinitialize() == 0) return 0;
        s.watchFonts() catch {};
        s.serial +%= 1;
        s.emit(fontconfig, "serial", c.g_variant_new_int32(s.serial));
        return 0;
    }

    fn deinit(s: *Settings) void {
        if (s.timer != 0) _ = c.g_source_remove(s.timer);
        for (s.monitors.items) |monitor| c.g_object_unref(monitor);
        s.monitors.deinit(std.heap.c_allocator);
        for (s.sources) |item| if (item) |source| {
            c.g_object_unref(source.settings);
            c.g_settings_schema_unref(source.schema);
        };
    }

    fn emit(s: *Settings, namespace: [*:0]const u8, key: [*:0]const u8, val: ?*c.GVariant) void {
        const v = c.g_variant_ref_sink(c.g_variant_new_variant(val));
        defer c.g_variant_unref(v);
        c.settings_emit_setting_changed(s.portal, namespace, key, v);
    }

    fn settingChanged(settings: *c.GSettings, key: [*:0]const u8, s: *Settings) callconv(.c) void {
        for (s.sources, schemas) |item, name| {
            const source = item orelse continue;
            if (source.settings != settings) continue;
            const val = c.g_settings_get_value(settings, key);
            defer c.g_variant_unref(val);
            s.emit(name.ptr, key, val);
            if (std.mem.eql(u8, name, desktop) and std.mem.eql(u8, std.mem.span(key), "color-scheme")) s.emit(appearance, key, s.value("color-scheme"));
            if (std.mem.eql(u8, name, accessibility) and std.mem.eql(u8, std.mem.span(key), "high-contrast")) s.emit(appearance, "contrast", s.value("contrast"));
            return;
        }
    }

    fn value(s: *Settings, key: []const u8) ?*c.GVariant {
        if (std.mem.eql(u8, key, "accent-color")) {
            const rgb = Palette.withAccent(s.accent).accent_bottom;
            return c.g_variant_new("(ddd)", channel(rgb.r), channel(rgb.g), channel(rgb.b));
        }
        const contrast = std.mem.eql(u8, key, "contrast");
        const setting = if (contrast) "high-contrast" else "color-scheme";
        for (s.sources, schemas) |item, name| {
            const source = item orelse continue;
            if (!std.mem.eql(u8, name, if (contrast) accessibility else desktop) or c.g_settings_schema_has_key(source.schema, setting) == 0) continue;
            return c.g_variant_new_uint32(@intCast(if (contrast) c.g_settings_get_boolean(source.settings, setting) else c.g_settings_get_enum(source.settings, setting)));
        }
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
        if (std.mem.eql(u8, std.mem.span(namespace), fontconfig) and std.mem.eql(u8, std.mem.span(key), "serial")) {
            c.settings_complete_read(portal, call, c.g_variant_new_variant(c.g_variant_new_int32(s.serial)));
            return 1;
        }
        for (s.sources, schemas) |item, name| {
            const source = item orelse continue;
            if (!std.mem.eql(u8, name, std.mem.span(namespace)) or c.g_settings_schema_has_key(source.schema, key) == 0) continue;
            const val = c.g_settings_get_value(source.settings, key);
            defer c.g_variant_unref(val);
            c.settings_complete_read(portal, call, c.g_variant_new_variant(val));
            return 1;
        }
        c.g_dbus_method_invocation_return_dbus_error(call, "org.freedesktop.portal.Error.NotFound", "Unknown setting");
        return 1;
    }

    fn matches(filters: [*:null]const ?[*:0]const u8, namespace: []const u8) bool {
        for (std.mem.span(filters)) |filter| {
            const pattern = std.mem.span(filter.?);
            if (pattern.len == 0 or std.mem.eql(u8, pattern, namespace)) return true;
            if (pattern[pattern.len - 1] == '*' and std.mem.startsWith(u8, namespace, pattern[0 .. pattern.len - 1])) return true;
        }
        return filters[0] == null;
    }

    fn readAll(portal: *c.Settings, call: *c.GDBusMethodInvocation, filters: [*:null]const ?[*:0]const u8, s: *Settings) callconv(.c) c_int {
        var result: c.GVariantBuilder = undefined;
        c.g_variant_builder_init(&result, @ptrCast("a{sa{sv}}"));
        for (s.sources, schemas) |item, name| {
            const source = item orelse continue;
            if (!matches(filters, name)) continue;
            var values: c.GVariantBuilder = undefined;
            c.g_variant_builder_init(&values, @ptrCast("a{sv}"));
            const names = c.g_settings_schema_list_keys(source.schema);
            defer c.g_strfreev(names);
            for (std.mem.span(names)) |key| {
                const val = c.g_settings_get_value(source.settings, key);
                defer c.g_variant_unref(val);
                c.g_variant_builder_add(&values, "{sv}", key, val);
            }
            c.g_variant_builder_add(&result, "{sa{sv}}", name.ptr, &values);
        }
        if (matches(filters, fontconfig)) {
            var values: c.GVariantBuilder = undefined;
            c.g_variant_builder_init(&values, @ptrCast("a{sv}"));
            c.g_variant_builder_add(&values, "{sv}", "serial", c.g_variant_new_int32(s.serial));
            c.g_variant_builder_add(&result, "{sa{sv}}", fontconfig, &values);
        }
        if (matches(filters, appearance)) {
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
        s.emit(appearance, "accent-color", s.value("accent-color"));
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
    // GSettings has locale-specific defaults, including the desktop clock format.
    _ = c.setlocale(c.LC_ALL, "");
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
    defer settings.deinit();
    try settings.watch();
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
