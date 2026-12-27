const std = @import("std");
const wstk = @import("wstk");
const c = @import("c");
const Options = @import("options.zig");
const Dialog = @import("dialog.zig");
const Chooser = @This();
const gpa = std.heap.c_allocator;
const String = [*:0]const u8;

io: std.Io,
env: *const std.process.Environ.Map,
loop: *c.GMainLoop,
display: ?*wstk.client.Display = null,
fonts: ?wstk.font.Library = null,

pub fn exportPortal(self: *Chooser, bus: *c.GDBusConnection) !*c.GDBusInterfaceSkeleton {
    const files = c.file_chooser_skeleton_new().?;
    errdefer c.g_object_unref(files);
    for ([_]String{ "handle-open-file", "handle-save-file", "handle-save-files" }) |signal|
        _ = c.g_signal_connect_data(files, signal, @ptrCast(&handle), self, null, 0);
    const skeleton: *c.GDBusInterfaceSkeleton = @ptrCast(@alignCast(files));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    return skeleton;
}

fn handle(_: *c.FileChooser, call: *c.GDBusMethodInvocation, path: String, _: String, parent: String, title: String, options: *c.GVariant, self: *Chooser) callconv(.c) c_int {
    self.show(call, path, std.mem.span(parent), std.mem.span(title), options) catch |err| {
        std.log.warn("FileChooser: {t}", .{err});
        reply(call, 2, null);
    };
    return 1;
}

fn show(self: *Chooser, call: *c.GDBusMethodInvocation, path: String, parent: [:0]const u8, title: []const u8, options: *c.GVariant) !void {
    const method = std.mem.span(c.g_dbus_method_invocation_get_method_name(call));
    const mode: Options.Mode = if (std.mem.eql(u8, method, "OpenFile")) .open else if (std.mem.eql(u8, method, "SaveFile")) .save else .batch;
    const r = try gpa.create(Request);
    errdefer gpa.destroy(r);
    r.* = .{ .call = call, .options = c.g_variant_ref(options).?, .object = c.request_skeleton_new().? };
    errdefer r.deinit();
    var opts = try Options.parse(r.arena.allocator(), mode, options);
    errdefer opts.deinit();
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
    try r.dialog.init(self.display.?, &self.fonts.?, config, wstk.ui.readAccent(gpa, self.io, self.env), opts, home, title);
    r.setParent(self.display.?, parent);
    r.watch = c.g_bus_watch_name_on_connection(bus, c.g_dbus_method_invocation_get_sender(call), 0, null, @ptrCast(&Request.vanished), r, null);
}

fn reply(call: *c.GDBusMethodInvocation, code: u32, result: ?*c.GVariant) void {
    const dict = result orelse c.g_variant_new_array(@ptrCast("{sv}"), null, 0);
    c.g_dbus_method_invocation_return_value(call, c.g_variant_new("(u@a{sv})", code, dict));
}

const Request = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    call: *c.GDBusMethodInvocation,
    options: *c.GVariant,
    object: *c.Request,
    watch: c_uint = 0,
    dialog: Dialog = undefined,
    imported: ?*c.struct_zxdg_imported_v2 = null,
    modal: ?*c.struct_xdg_dialog_v1 = null,

    fn skeleton(r: *Request) *c.GDBusInterfaceSkeleton {
        return @ptrCast(@alignCast(r.object));
    }

    fn setParent(r: *Request, d: *wstk.client.Display, parent: [:0]const u8) void {
        const prefix = "wayland:";
        if (!std.mem.startsWith(u8, parent, prefix) or parent.len == prefix.len) return;
        const importer = d.global("zxdg_importer_v2") orelse return;
        const imp: *c.struct_zxdg_importer_v2 = @ptrCast(c.wl_registry_bind(d.registry, importer.name, &c.zxdg_importer_v2_interface, 1) orelse return);
        defer c.zxdg_importer_v2_destroy(imp);
        r.imported = c.zxdg_importer_v2_import_toplevel(imp, parent[prefix.len..].ptr) orelse return;
        c.zxdg_imported_v2_set_parent_of(r.imported, r.dialog.window.wl);
        if (!r.dialog.options.modal) return;
        const manager = d.global("xdg_wm_dialog_v1") orelse return;
        const wm: *c.struct_xdg_wm_dialog_v1 = @ptrCast(c.wl_registry_bind(d.registry, manager.name, &c.xdg_wm_dialog_v1_interface, 1) orelse return);
        defer c.xdg_wm_dialog_v1_destroy(wm);
        r.modal = c.xdg_wm_dialog_v1_get_xdg_dialog(wm, r.dialog.window.toplevel) orelse return;
        c.xdg_dialog_v1_set_modal(r.modal);
    }

    fn close(obj: *c.Request, call: *c.GDBusMethodInvocation, r: *Request) callconv(.c) c_int {
        if (c.g_strcmp0(c.g_dbus_method_invocation_get_sender(call), c.g_dbus_method_invocation_get_sender(r.call)) != 0) {
            c.g_dbus_method_invocation_return_dbus_error(call, "org.freedesktop.DBus.Error.AccessDenied", "Not the owner of this request");
            return 1;
        }
        c.request_complete_close(obj, call);
        finish(&r.dialog, null);
        return 1;
    }

    fn vanished(_: *c.GDBusConnection, _: String, r: *Request) callconv(.c) void {
        finish(&r.dialog, null);
    }

    fn deinit(r: *Request) void {
        c.g_object_unref(r.object);
        c.g_variant_unref(r.options);
        r.arena.deinit();
    }
};

pub fn finish(dialog: *Dialog, result: ?*c.GVariant) void {
    const r: *Request = @fieldParentPtr("dialog", dialog);
    c.g_bus_unwatch_name(r.watch);
    c.g_dbus_interface_skeleton_unexport(r.skeleton());
    if (r.modal) |m| c.xdg_dialog_v1_destroy(m);
    if (r.imported) |p| c.zxdg_imported_v2_destroy(p);
    dialog.deinit();
    reply(r.call, if (result == null) 1 else 0, result);
    r.deinit();
    gpa.destroy(r);
}
