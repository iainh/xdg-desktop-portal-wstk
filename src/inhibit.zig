//! Inhibitors live until Request.Close, independently of monitoring sessions.
const std = @import("std");
const c = @import("c");
const options = @import("options.zig");
const alloc = std.heap.c_allocator;
const String = [*:0]const u8;
const Call = *c.GDBusMethodInvocation;
const Bus = *c.GDBusConnection;
const Skeleton = *c.GDBusInterfaceSkeleton;

const manager = "org.gnome.SessionManager";
const manager_path = "/org/gnome/SessionManager";
const client = manager ++ ".ClientPrivate";
const saver = "org.freedesktop.ScreenSaver";
const saver_path = "/org/freedesktop/ScreenSaver";
const login = "org.freedesktop.login1";
const login_path = "/org/freedesktop/login1";
const login_iface = login ++ ".Manager";

// One portal and main context for the lifetime of the process.
var session_bus: Bus = undefined;
var system_bus: ?Bus = null;
var portal: *c.Inhibit = undefined;
var gnome: Service = .{ .name = manager, .path = manager_path };
var fdo: Service = .{ .name = saver, .path = saver_path };
var gnome_saver: Service = .{ .name = "org.gnome.ScreenSaver", .path = "/org/gnome/ScreenSaver" };

fn eq(a: String, b: String) bool {
    return c.g_strcmp0(a, b) == 0;
}

fn fail(call: Call, message: String) c_int {
    c.g_dbus_method_invocation_return_dbus_error(call, "org.freedesktop.portal.Error.Failed", message);
    return 1;
}

fn send(dest: String, path: String, iface: String, method: String, args: ?*c.GVariant) void {
    c.g_dbus_connection_call(session_bus, dest, path, iface, method, args, null, c.G_DBUS_CALL_FLAGS_NO_AUTO_START, -1, null, null, null);
}

// WayStep counts every live idle inhibitor, including one on a roleless
// surface. A separate display keeps this independent of the dialog loop.
const Idle = struct {
    display: *c.struct_wl_display,
    surface: *c.struct_wl_surface,
    inhibitor: *c.struct_zwp_idle_inhibitor_v1,

    const Globals = struct {
        compositor: u32 = 0,
        inhibit: u32 = 0,

        fn global(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32, iface: [*c]const u8, _: u32) callconv(.c) void {
            const g: *Globals = @ptrCast(@alignCast(data));
            if (eq(iface, "wl_compositor")) g.compositor = name;
            if (eq(iface, "zwp_idle_inhibit_manager_v1")) g.inhibit = name;
        }

        fn remove(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}
    };

    fn acquire() ?Idle {
        const display = c.wl_display_connect(null) orelse return null;
        var keep = false;
        defer if (!keep) c.wl_display_disconnect(display);
        const registry = c.wl_display_get_registry(display) orelse return null;
        defer c.wl_registry_destroy(registry);
        var g: Globals = .{};
        const listener: c.struct_wl_registry_listener = .{ .global = Globals.global, .global_remove = Globals.remove };
        if (c.wl_registry_add_listener(registry, &listener, &g) < 0 or c.wl_display_roundtrip(display) < 0 or g.compositor == 0 or g.inhibit == 0) return null;
        const compositor: *c.struct_wl_compositor = @ptrCast(c.wl_registry_bind(registry, g.compositor, &c.wl_compositor_interface, 1) orelse return null);
        defer c.wl_compositor_destroy(compositor);
        const m: *c.struct_zwp_idle_inhibit_manager_v1 = @ptrCast(c.wl_registry_bind(registry, g.inhibit, &c.zwp_idle_inhibit_manager_v1_interface, 1) orelse return null);
        defer c.zwp_idle_inhibit_manager_v1_destroy(m);
        const surface = c.wl_compositor_create_surface(compositor) orelse return null;
        defer if (!keep) c.wl_surface_destroy(surface);
        const inh = c.zwp_idle_inhibit_manager_v1_create_inhibitor(m, surface) orelse return null;
        defer if (!keep) c.zwp_idle_inhibitor_v1_destroy(inh);
        // Neither the inhibitor nor an unmapped v1 surface receives events.
        if (c.wl_display_roundtrip(display) < 0) return null;
        keep = true;
        return .{ .display = display, .surface = surface, .inhibitor = inh };
    }

    fn release(i: Idle) void {
        c.zwp_idle_inhibitor_v1_destroy(i.inhibitor);
        c.wl_surface_destroy(i.surface);
        _ = c.wl_display_flush(i.display);
        c.wl_display_disconnect(i.display);
    }
};

const Handle = struct {
    skeleton: Skeleton,
    owner: String,
    watch: u32,

    fn init(obj: anytype, call: Call, path: String, data: anytype) ?Handle {
        const T = @TypeOf(data.*);
        const skeleton: Skeleton = @ptrCast(@alignCast(obj));
        if (c.g_dbus_interface_skeleton_export(skeleton, session_bus, path, null) == 0) {
            c.g_object_unref(obj);
            return null;
        }
        const owner = c.g_strdup(c.g_dbus_method_invocation_get_sender(call));
        _ = c.g_signal_connect_data(obj, "handle-close", @ptrCast(&T.close), data, null, 0);
        const watch = c.g_bus_watch_name_on_connection(session_bus, owner, 0, null, @ptrCast(&T.vanished), data, null);
        return .{ .skeleton = skeleton, .owner = owner, .watch = watch };
    }

    fn owns(h: Handle, call: Call) bool {
        return eq(h.owner, c.g_dbus_method_invocation_get_sender(call));
    }

    fn deinit(h: Handle) void {
        c.g_bus_unwatch_name(h.watch);
        c.g_free(@constCast(h.owner));
        c.g_dbus_interface_skeleton_unexport(h.skeleton);
        c.g_object_unref(h.skeleton);
    }
};

const Request = struct {
    handle: ?Handle,
    pending: ?Call,
    idle: ?Idle = null,
    fds: ?*c.GUnixFDList = null,
    service: ?*Service = null,
    destination: String = undefined,
    cookie: ?u32 = null,

    fn close(obj: *c.Request, call: Call, r: *Request) callconv(.c) c_int {
        if (!r.handle.?.owns(call)) return fail(call, "Not the request owner");
        c.request_complete_close(obj, call);
        r.release();
        return 1;
    }

    fn vanished(_: ?Bus, _: String, r: *Request) callconv(.c) void {
        r.release();
    }

    fn release(r: *Request) void {
        if (r.handle) |h| h.deinit();
        r.handle = null;
        if (r.idle) |i| i.release();
        r.idle = null;
        // A late reply still needs to return its cookie or file descriptor.
        if (r.pending != null) return;
        if (r.fds) |fds| c.g_object_unref(fds);
        if (r.service) |s| {
            if (r.cookie) |cookie| send(r.destination, s.path, s.name, if (s == &gnome) "Uninhibit" else "UnInhibit", c.g_variant_new("(u)", cookie));
            c.g_free(@constCast(r.destination));
        }
        alloc.destroy(r);
    }

    fn finish(r: *Request, ok: bool) void {
        const call = r.pending.?;
        r.pending = null;
        if (ok and r.handle != null) {
            c.inhibit_complete_inhibit(portal, call);
        } else {
            _ = fail(call, "Could not acquire inhibitor");
            r.release();
        }
    }

    fn acquired(bus: Bus, result: *c.GAsyncResult, r: *Request) callconv(.c) void {
        if (r.service != null) {
            const v = c.g_dbus_connection_call_finish(bus, result, null) orelse return r.finish(false);
            defer c.g_variant_unref(v);
            var cookie: u32 = undefined;
            c.g_variant_get(v, "(u)", &cookie);
            r.cookie = cookie;
            r.finish(true);
        } else {
            const v = c.g_dbus_connection_call_with_unix_fd_list_finish(bus, &r.fds, result, null) orelse return r.finish(false);
            defer c.g_variant_unref(v);
            var index: c_int = undefined;
            c.g_variant_get(v, "(h)", &index);
            r.finish(r.fds != null and index >= 0 and index < c.g_unix_fd_list_get_length(r.fds));
        }
    }
};

fn inhibit(_: *c.Inhibit, call: Call, path: String, app: String, _: String, flags: u32, opts: *c.GVariant) callconv(.c) c_int {
    if (flags == 0 or flags > 15) return fail(call, "Invalid inhibition flags");
    if (flags & 3 != 0 and gnome.owner == null) return fail(call, "Logout and switching require a session manager");
    const r = alloc.create(Request) catch return fail(call, "Out of memory");
    const h = Handle.init(c.request_skeleton_new().?, call, path, r) orelse {
        alloc.destroy(r);
        return fail(call, "Cannot export request");
    };
    r.* = .{ .handle = h, .pending = call };
    const reason = options.string(opts, "reason").ptr;
    if (flags & 8 != 0) r.idle = Idle.acquire();
    r.service = if (gnome.owner != null) &gnome else if (flags == 8 and fdo.owner != null) &fdo else null;
    if (r.service) |s| {
        // Don't return a stale cookie to a replacement service.
        r.destination = c.g_strdup(s.owner.?);
        const args = if (s == &gnome) c.g_variant_new("(susu)", app, @as(u32, 0), reason, flags) else c.g_variant_new("(ss)", app, reason);
        c.g_dbus_connection_call(session_bus, r.destination, s.path, s.name, "Inhibit", args, @ptrCast("(u)"), 0, -1, null, @ptrCast(&Request.acquired), r);
    } else if (flags == 8 and r.idle != null) {
        r.finish(true);
    } else if (system_bus) |bus| {
        const what: String = if (flags == 4) "sleep" else if (flags == 8) "idle" else "sleep:idle";
        const args = c.g_variant_new("(ssss)", what, app, reason, "block");
        c.g_dbus_connection_call_with_unix_fd_list(bus, login, login_path, login_iface, "Inhibit", args, @ptrCast("(h)"), 0, -1, null, null, @ptrCast(&Request.acquired), r);
    } else r.finish(false);
    return 1;
}

var monitors: std.ArrayList(*Monitor) = .empty;
const State = enum(u32) { running = 1, query = 2, ending = 3 };
var state: State = .running;
var login_state: State = .running;
var query_timer: u32 = 0;
var client_path: ?String = null;

const Monitor = struct {
    handle: Handle,
    pending: bool = false,

    fn path(m: *Monitor) String {
        return c.g_dbus_interface_skeleton_get_object_path(m.handle.skeleton);
    }

    fn emit(m: *Monitor) void {
        var values: c.GVariantBuilder = undefined;
        c.g_variant_builder_init(&values, @ptrCast("a{sv}"));
        c.g_variant_builder_add(&values, "{sv}", "session-state", c.g_variant_new_uint32(@backingInt(state)));
        c.g_variant_builder_add(&values, "{sv}", "screensaver-active", c.g_variant_new_boolean(@intFromBool(fdo.active or gnome_saver.active)));
        c.inhibit_emit_state_changed(portal, m.path(), c.g_variant_builder_end(&values));
    }

    fn close(obj: *c.Session, call: Call, m: *Monitor) callconv(.c) c_int {
        if (!m.handle.owns(call)) return fail(call, "Not the session owner");
        c.session_complete_close(obj, call);
        m.release();
        return 1;
    }

    fn vanished(_: ?Bus, _: String, m: *Monitor) callconv(.c) void {
        m.release();
    }

    fn release(m: *Monitor) void {
        _ = monitors.swapRemove(std.mem.indexOfScalar(*Monitor, monitors.items, m).?);
        m.handle.deinit();
        alloc.destroy(m);
        checkPending();
    }
};

fn createMonitor(_: *c.Inhibit, call: Call, _: String, path: String, _: String, _: String) callconv(.c) c_int {
    monitors.ensureUnusedCapacity(alloc, 1) catch return fail(call, "Out of memory");
    const m = alloc.create(Monitor) catch return fail(call, "Out of memory");
    const obj = c.session_skeleton_new().?;
    c.session_set_version(obj, 1);
    const h = Handle.init(obj, call, path, m) orelse {
        alloc.destroy(m);
        c.inhibit_complete_create_monitor(portal, call, 2);
        return 1;
    };
    m.* = .{ .handle = h };
    monitors.appendAssumeCapacity(m);
    c.inhibit_complete_create_monitor(portal, call, 0);
    m.emit();
    return 1;
}

fn changed() void {
    for (monitors.items) |m| m.emit();
}

fn setState(next: State) void {
    if (state == next) return;
    state = next;
    changed();
}

fn endQuery(ack: bool) void {
    if (query_timer != 0) _ = c.g_source_remove(query_timer);
    query_timer = 0;
    for (monitors.items) |m| m.pending = false;
    if (ack) send(gnome.owner.?, client_path.?, client, "EndSessionResponse", c.g_variant_new("(bs)", @as(c_int, 1), ""));
}

fn timeout(_: ?*anyopaque) callconv(.c) c_int {
    query_timer = 0;
    endQuery(true);
    return 0;
}

fn checkPending() void {
    if (query_timer == 0) return;
    for (monitors.items) |m| if (m.pending) return;
    endQuery(true);
}

fn queryEndResponse(_: *c.Inhibit, call: Call, path: String) callconv(.c) c_int {
    for (monitors.items) |m| {
        if (eq(path, m.path()) and m.handle.owns(call)) {
            m.pending = false;
            checkPending();
            c.inhibit_complete_query_end_response(portal, call);
            return 1;
        }
    }
    return fail(call, "Unknown session");
}

fn clientSignal(_: Bus, sender: String, path: String, _: String, name: String, _: *c.GVariant, _: ?*anyopaque) callconv(.c) void {
    if (!eq(sender, gnome.owner orelse return) or !eq(path, client_path orelse return)) return;
    if (eq(name, "QueryEndSession")) {
        if (query_timer == 0) {
            for (monitors.items) |m| m.pending = true;
            query_timer = c.g_timeout_add(1000, timeout, null);
        }
        state = .query;
        changed();
        checkPending();
    } else if (eq(name, "CancelEndSession")) {
        endQuery(false);
        setState(.running);
    } else if (eq(name, "EndSession")) {
        // Notify monitors before allowing the manager to terminate us.
        setState(.ending);
        endQuery(true);
    }
}

fn shutdown(_: Bus, _: String, _: String, _: String, _: String, args: *c.GVariant, _: ?*anyopaque) callconv(.c) void {
    if (c.g_variant_is_of_type(args, @ptrCast("(b)")) == 0) return;
    var ending: c_int = undefined;
    c.g_variant_get(args, "(b)", &ending);
    login_state = if (ending != 0) .ending else .running;
    if (client_path == null) setState(login_state);
}

const Service = struct {
    name: String,
    path: String,
    owner: ?String = null,
    active: bool = false,
    pending: ?*Lookup = null,

    fn setActive(s: *Service, value: bool) void {
        const previous = fdo.active or gnome_saver.active;
        s.active = value;
        if (previous != (fdo.active or gnome_saver.active)) changed();
    }

    fn activeChanged(_: Bus, sender: String, _: String, _: String, _: String, args: *c.GVariant, s: *Service) callconv(.c) void {
        if (!eq(sender, s.owner orelse return) or c.g_variant_is_of_type(args, @ptrCast("(b)")) == 0) return;
        var active: c_int = undefined;
        c.g_variant_get(args, "(b)", &active);
        s.pending = null; // Ignore a late GetActive snapshot.
        s.setActive(active != 0);
    }

    const Lookup = struct { service: *Service };

    fn ready(bus: Bus, result: *c.GAsyncResult, lookup: *Lookup) callconv(.c) void {
        defer alloc.destroy(lookup);
        const reply = c.g_dbus_connection_call_finish(bus, result, null);
        defer if (reply) |v| c.g_variant_unref(v);
        const s = lookup.service;
        if (s.pending != lookup) return;
        s.pending = null;
        const v = reply orelse return;
        if (s != &gnome) {
            activeChanged(bus, s.owner.?, s.path, s.name, "ActiveChanged", v, s);
        } else {
            var path: String = undefined;
            c.g_variant_get(v, "(o)", &path);
            client_path = path;
            setState(.running);
        }
    }

    fn appeared(bus: Bus, _: String, owner: String, s: *Service) callconv(.c) void {
        s.owner = c.g_strdup(owner);
        const lookup = alloc.create(Lookup) catch return;
        lookup.* = .{ .service = s };
        s.pending = lookup;
        if (s != &gnome) {
            c.g_dbus_connection_call(bus, owner, s.path, s.name, "GetActive", null, @ptrCast("(b)"), 0, -1, null, @ptrCast(&ready), lookup);
        } else {
            c.g_dbus_connection_call(bus, owner, s.path, s.name, "RegisterClient", c.g_variant_new("(ss)", "org.freedesktop.portal", ""), @ptrCast("(o)"), 0, -1, null, @ptrCast(&ready), lookup);
        }
    }

    fn vanished(_: ?Bus, _: String, s: *Service) callconv(.c) void {
        c.g_free(@constCast(s.owner orelse return));
        s.owner = null;
        s.pending = null;
        if (s != &gnome) {
            s.setActive(false);
        } else {
            if (client_path) |p| c.g_free(@constCast(p));
            client_path = null;
            endQuery(false);
            setState(login_state);
        }
    }
};

pub fn exportPortal(bus: *c.GDBusConnection) !*c.GDBusInterfaceSkeleton {
    session_bus = bus;
    portal = c.inhibit_skeleton_new().?;
    errdefer c.g_object_unref(portal);
    _ = c.g_signal_connect_data(portal, "handle-inhibit", @ptrCast(&inhibit), null, null, 0);
    _ = c.g_signal_connect_data(portal, "handle-create-monitor", @ptrCast(&createMonitor), null, null, 0);
    _ = c.g_signal_connect_data(portal, "handle-query-end-response", @ptrCast(&queryEndResponse), null, null, 0);
    const skeleton: Skeleton = @ptrCast(@alignCast(portal));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    _ = c.g_dbus_connection_signal_subscribe(bus, manager, client, null, null, null, 0, @ptrCast(&clientSignal), null, null);
    for ([_]*Service{ &gnome, &fdo, &gnome_saver }) |s| {
        if (s != &gnome) _ = c.g_dbus_connection_signal_subscribe(bus, s.name, s.name, "ActiveChanged", s.path, null, 0, @ptrCast(&Service.activeChanged), s, null);
        _ = c.g_bus_watch_name_on_connection(bus, s.name, 0, @ptrCast(&Service.appeared), @ptrCast(&Service.vanished), s, null);
    }
    system_bus = c.g_bus_get_sync(c.G_BUS_TYPE_SYSTEM, null, null);
    if (system_bus) |sys| {
        c.g_dbus_connection_set_exit_on_close(sys, 0);
        _ = c.g_dbus_connection_signal_subscribe(sys, login, login_iface, "PrepareForShutdown", login_path, null, 0, @ptrCast(&shutdown), null, null);
    }
    return skeleton;
}
