const std = @import("std");
const wstk = @import("wstk");
const c = @import("c");
const Options = @import("options.zig");
const Dialog = @import("dialog.zig");
const AppDialog = @import("app_dialog.zig");
const AccessDialog = @import("access_dialog.zig");
const Form = @import("form.zig");
const Print = @import("print.zig");
const Chooser = @This();
const gpa = std.heap.c_allocator;
const String = [*:0]const u8;

io: std.Io,
env: *const std.process.Environ.Map,
loop: *c.GMainLoop,
display: ?*wstk.client.Display = null,
fonts: ?wstk.font.Library = null,
apps: std.StringHashMapUnmanaged(*Request) = .empty,

pub fn exportPortal(self: *Chooser, bus: *c.GDBusConnection) !*c.GDBusInterfaceSkeleton {
    const files = c.file_chooser_skeleton_new().?;
    errdefer c.g_object_unref(files);
    for ([_]String{ "handle-open-file", "handle-save-file", "handle-save-files" }) |signal|
        _ = c.g_signal_connect_data(files, signal, @ptrCast(&handle), self, null, 0);
    const skeleton: *c.GDBusInterfaceSkeleton = @ptrCast(@alignCast(files));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    return skeleton;
}

pub fn exportApps(self: *Chooser, bus: *c.GDBusConnection) !*c.GDBusInterfaceSkeleton {
    const apps = c.app_chooser_skeleton_new().?;
    errdefer c.g_object_unref(apps);
    _ = c.g_signal_connect_data(apps, "handle-choose-application", @ptrCast(&chooseApp), self, null, 0);
    _ = c.g_signal_connect_data(apps, "handle-update-choices", @ptrCast(&update), self, null, 0);
    const skeleton: *c.GDBusInterfaceSkeleton = @ptrCast(@alignCast(apps));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    return skeleton;
}

pub fn exportAccess(self: *Chooser, bus: *c.GDBusConnection) !*c.GDBusInterfaceSkeleton {
    const access = c.access_skeleton_new().?;
    errdefer c.g_object_unref(access);
    _ = c.g_signal_connect_data(access, "handle-access-dialog", @ptrCast(&askAccess), self, null, 0);
    const skeleton: *c.GDBusInterfaceSkeleton = @ptrCast(@alignCast(access));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    return skeleton;
}

fn askAccess(_: *c.Access, call: *c.GDBusMethodInvocation, path: String, app: String, parent: String, title: String, subtitle: String, body: String, options: *c.GVariant, self: *Chooser) callconv(.c) c_int {
    const prompt: AccessDialog.Prompt = .{ .app = std.mem.span(app), .title = std.mem.span(title), .subtitle = std.mem.span(subtitle), .body = std.mem.span(body) };
    self.show(call, path, std.mem.span(parent), .{ .access = prompt }, options) catch |err| {
        std.log.warn("Access: {t}", .{err});
        reply(call, 2, null);
    };
    return 1;
}

pub fn exportAccount(self: *Chooser, bus: *c.GDBusConnection) !*c.GDBusInterfaceSkeleton {
    const account = c.account_skeleton_new().?;
    errdefer c.g_object_unref(account);
    _ = c.g_signal_connect_data(account, "handle-get-user-information", @ptrCast(&getUser), self, null, 0);
    const skeleton: *c.GDBusInterfaceSkeleton = @ptrCast(@alignCast(account));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    return skeleton;
}

fn getUser(_: *c.Account, call: *c.GDBusMethodInvocation, path: String, app: String, parent: String, options: *c.GVariant, self: *Chooser) callconv(.c) c_int {
    self.show(call, path, std.mem.span(parent), .{ .form = .{ .app = std.mem.span(app) } }, options) catch |err| {
        std.log.warn("Account: {t}", .{err});
        reply(call, 2, null);
    };
    return 1;
}

pub fn exportLauncher(self: *Chooser, bus: *c.GDBusConnection) !*c.GDBusInterfaceSkeleton {
    const launcher = c.dynamic_launcher_skeleton_new().?;
    errdefer c.g_object_unref(launcher);
    c.dynamic_launcher_set_version(launcher, 1);
    c.dynamic_launcher_set_supported_launcher_types(launcher, 3);
    _ = c.g_signal_connect_data(launcher, "handle-prepare-install", @ptrCast(&prepareInstall), self, null, 0);
    _ = c.g_signal_connect_data(launcher, "handle-request-install-token", @ptrCast(&requestToken), self, null, 0);
    const skeleton: *c.GDBusInterfaceSkeleton = @ptrCast(@alignCast(launcher));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    return skeleton;
}

fn prepareInstall(_: *c.DynamicLauncher, call: *c.GDBusMethodInvocation, path: String, app: String, parent: String, name: String, icon: *c.GVariant, options: *c.GVariant, self: *Chooser) callconv(.c) c_int {
    self.show(call, path, std.mem.span(parent), .{ .form = .{ .app = std.mem.span(app), .name = std.mem.span(name), .icon = icon } }, options) catch |err| {
        std.log.warn("DynamicLauncher: {t}", .{err});
        reply(call, 2, null);
    };
    return 1;
}

fn requestToken(obj: *c.DynamicLauncher, call: *c.GDBusMethodInvocation, app: String, _: *c.GVariant, _: *Chooser) callconv(.c) c_int {
    // Match the software centres trusted by the GTK backend.
    const trusted = [_][]const u8{ "org.gnome.Software", "org.gnome.SoftwareDevel", "io.elementary.appcenter", "org.kde.discover" };
    for (trusted) |id| {
        if (std.mem.eql(u8, std.mem.span(app), id)) {
            c.dynamic_launcher_complete_request_install_token(obj, call, 0);
            return 1;
        }
    }
    c.dynamic_launcher_complete_request_install_token(obj, call, 2);
    return 1;
}

const Choices = [*:null]const ?String;

fn chooseApp(_: *c.AppChooser, call: *c.GDBusMethodInvocation, path: String, _: String, parent: String, choices: Choices, options: *c.GVariant, self: *Chooser) callconv(.c) c_int {
    self.show(call, path, std.mem.span(parent), .{ .apps = choices }, options) catch |err| {
        std.log.warn("AppChooser: {t}", .{err});
        reply(call, 2, null);
    };
    return 1;
}

fn update(obj: *c.AppChooser, call: *c.GDBusMethodInvocation, path: String, choices: Choices, self: *Chooser) callconv(.c) c_int {
    const r = self.apps.get(std.mem.span(path)) orelse {
        c.g_dbus_method_invocation_return_dbus_error(call, "org.freedesktop.portal.Error.NotFound", "No such application chooser");
        return 1;
    };
    if (!r.authorized(call)) return 1;
    r.dialog.apps.update(std.mem.span(choices)) catch {
        c.g_dbus_method_invocation_return_dbus_error(call, "org.freedesktop.portal.Error.Failed", "Could not update application list");
        return 1;
    };
    c.app_chooser_complete_update_choices(obj, call);
    return 1;
}

fn handle(_: *c.FileChooser, call: *c.GDBusMethodInvocation, path: String, _: String, parent: String, title: String, options: *c.GVariant, self: *Chooser) callconv(.c) c_int {
    self.show(call, path, std.mem.span(parent), .{ .files = std.mem.span(title) }, options) catch |err| {
        std.log.warn("FileChooser: {t}", .{err});
        reply(call, 2, null);
    };
    return 1;
}

const Input = union(enum) { files: []const u8, apps: Choices, access: AccessDialog.Prompt, form: Form.Prompt, print: Print.Input };

pub fn show(self: *Chooser, call: *c.GDBusMethodInvocation, path: String, parent: [:0]const u8, input: Input, options: *c.GVariant) !void {
    const r = try gpa.create(Request);
    errdefer gpa.destroy(r);
    r.* = .{ .chooser = self, .call = call, .options = c.g_variant_ref(options).?, .object = c.request_skeleton_new().? };
    errdefer r.deinit();
    if (self.display == null) {
        self.display = try wstk.client.Display.connect();
        c.g_main_loop_quit(self.loop);
    }
    if (self.fonts == null) self.fonts = try wstk.font.Library.init(gpa, .{});
    const bus = c.g_dbus_method_invocation_get_connection(call);
    _ = c.g_signal_connect_data(r.object, "handle-close", @ptrCast(&Request.close), r, null, 0);
    if (c.g_dbus_interface_skeleton_export(r.skeleton(), bus, path, null) == 0) return error.DuplicateRequest;
    errdefer c.g_dbus_interface_skeleton_unexport(r.skeleton());
    const home = wstk.gnustep_paths.homeDir(self.env);
    const config = wstk.gtk_settings.fontConfig(r.arena.allocator(), self.io, self.env, home) orelse wstk.ui.FontConfig{};
    const accent = wstk.ui.readAccent(gpa, self.io, self.env);
    const window: ?*wstk.client.Surface = switch (input) {
        .print => |job| blk: {
            r.dialog = .{ .print = undefined };
            try r.dialog.print.init(r, config, accent, job);
            break :blk r.dialog.print.window;
        },
        .form => |app| blk: {
            r.dialog = .{ .form = undefined };
            try r.dialog.form.init(r, config, accent, app);
            break :blk r.dialog.form.window;
        },
        .access => |prompt| blk: {
            r.dialog = .{ .access = undefined };
            try r.dialog.access.init(r, config, accent, prompt);
            break :blk r.dialog.access.window;
        },
        .files => |title| blk: {
            const method = std.mem.span(c.g_dbus_method_invocation_get_method_name(call));
            const mode: Options.Mode = if (std.mem.eql(u8, method, "OpenFile")) .open else if (std.mem.eql(u8, method, "SaveFile")) .save else .batch;
            var opts = try Options.parse(r.arena.allocator(), mode, options);
            errdefer opts.deinit();
            r.dialog = .{ .files = undefined };
            try r.dialog.files.init(r, self.display.?, &self.fonts.?, config, accent, opts, home, title);
            break :blk r.dialog.files.window;
        },
        .apps => |choices| blk: {
            const key = std.mem.span(c.g_dbus_interface_skeleton_get_object_path(r.skeleton()));
            try self.apps.put(gpa, key, r);
            errdefer _ = self.apps.remove(key);
            r.dialog = .{ .apps = undefined };
            try r.dialog.apps.init(r, config, accent, std.mem.span(choices));
            break :blk r.dialog.apps.window;
        },
    };
    if (window) |surface| {
        r.setParent(surface, parent);
        const token = Options.string(options, "activation_token");
        if (token.len > 0) self.display.?.activateWith(surface, token);
    }
    r.watch = c.g_bus_watch_name_on_connection(bus, c.g_dbus_method_invocation_get_sender(call), 0, null, @ptrCast(&Request.vanished), r, null);
}

pub fn reply(call: *c.GDBusMethodInvocation, code: u32, result: ?*c.GVariant) void {
    const dict = result orelse c.g_variant_new_array(@ptrCast("{sv}"), null, 0);
    c.g_dbus_method_invocation_return_value(call, c.g_variant_new("(u@a{sv})", code, dict));
}

pub const Request = struct {
    chooser: *Chooser,
    arena: std.heap.ArenaAllocator = .init(gpa),
    call: *c.GDBusMethodInvocation,
    options: *c.GVariant,
    object: *c.Request,
    watch: c_uint = 0,
    dialog: union(enum) { files: Dialog, apps: AppDialog, access: AccessDialog, form: Form, print: Print } = undefined,
    imported: ?*c.struct_zxdg_imported_v2 = null,
    modal: ?*c.struct_xdg_dialog_v1 = null,

    fn skeleton(r: *Request) *c.GDBusInterfaceSkeleton {
        return @ptrCast(@alignCast(r.object));
    }

    fn setParent(r: *Request, window: *wstk.client.Surface, parent: [:0]const u8) void {
        const d = window.disp;
        const prefix = "wayland:";
        if (!std.mem.startsWith(u8, parent, prefix) or parent.len == prefix.len) return;
        const importer = d.global("zxdg_importer_v2") orelse return;
        const imp: *c.struct_zxdg_importer_v2 = @ptrCast(c.wl_registry_bind(d.registry, importer.name, &c.zxdg_importer_v2_interface, 1) orelse return);
        defer c.zxdg_importer_v2_destroy(imp);
        r.imported = c.zxdg_importer_v2_import_toplevel(imp, parent[prefix.len..].ptr) orelse return;
        c.zxdg_imported_v2_set_parent_of(r.imported, window.wl);
        if (!Options.boolean(r.options, "modal", true)) return;
        const manager = d.global("xdg_wm_dialog_v1") orelse return;
        const wm: *c.struct_xdg_wm_dialog_v1 = @ptrCast(c.wl_registry_bind(d.registry, manager.name, &c.xdg_wm_dialog_v1_interface, 1) orelse return);
        defer c.xdg_wm_dialog_v1_destroy(wm);
        r.modal = c.xdg_wm_dialog_v1_get_xdg_dialog(wm, window.toplevel) orelse return;
        c.xdg_dialog_v1_set_modal(r.modal);
    }

    fn authorized(r: *Request, call: *c.GDBusMethodInvocation) bool {
        if (c.g_strcmp0(c.g_dbus_method_invocation_get_sender(call), c.g_dbus_method_invocation_get_sender(r.call)) == 0) return true;
        c.g_dbus_method_invocation_return_dbus_error(call, "org.freedesktop.DBus.Error.AccessDenied", "Not the owner of this request");
        return false;
    }

    fn close(obj: *c.Request, call: *c.GDBusMethodInvocation, r: *Request) callconv(.c) c_int {
        if (!r.authorized(call)) return 1;
        c.request_complete_close(obj, call);
        r.respond(switch (r.dialog) {
            .files, .apps => 1,
            else => 2,
        }, null);
        return 1;
    }

    fn vanished(_: *c.GDBusConnection, _: String, r: *Request) callconv(.c) void {
        r.finish(null);
    }

    fn deinit(r: *Request) void {
        c.g_object_unref(r.object);
        c.g_variant_unref(r.options);
        r.arena.deinit();
    }

    pub fn finish(r: *Request, result: ?*c.GVariant) void {
        r.respond(if (result == null) 1 else 0, result);
    }

    pub fn respond(r: *Request, code: u32, result: ?*c.GVariant) void {
        c.g_bus_unwatch_name(r.watch);
        if (r.dialog == .apps) _ = r.chooser.apps.remove(std.mem.span(c.g_dbus_interface_skeleton_get_object_path(r.skeleton())));
        c.g_dbus_interface_skeleton_unexport(r.skeleton());
        if (r.modal) |m| c.xdg_dialog_v1_destroy(m);
        if (r.imported) |p| c.zxdg_imported_v2_destroy(p);
        switch (r.dialog) {
            inline else => |*dialog| dialog.deinit(),
        }
        reply(r.call, code, result);
        r.deinit();
        gpa.destroy(r);
    }
};
