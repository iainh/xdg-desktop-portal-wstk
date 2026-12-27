const c = @import("c");
const Options = @import("options.zig");
const String = [*:0]const u8;

fn recipients(uri: *c.GString, options: *c.GVariant, key: String, prefix: String) void {
    const list = c.g_variant_lookup_value(options, key, @ptrCast("as")) orelse return;
    defer c.g_variant_unref(list);
    for (0..c.g_variant_n_children(list)) |i| {
        var address: String = undefined;
        c.g_variant_get_child(list, i, "&s", &address);
        _ = c.g_string_append(uri, if (i == 0) prefix else ",");
        _ = c.g_string_append_uri_escaped(uri, address, "@", 0);
    }
}

fn launch(options: *c.GVariant) bool {
    const app = c.g_app_info_get_default_for_uri_scheme("mailto") orelse return false;
    defer c.g_object_unref(app);
    const uri = c.g_string_new("mailto:");
    defer _ = c.g_string_free(uri, 1);
    const address = Options.string(options, "address");
    _ = c.g_string_append_uri_escaped(uri, address.ptr, "@", 0);
    recipients(uri, options, "addresses", if (address.len == 0) "" else ",");
    _ = c.g_string_append(uri, "?subject=");
    _ = c.g_string_append_uri_escaped(uri, Options.string(options, "subject").ptr, null, 0);
    _ = c.g_string_append(uri, "&body=");
    _ = c.g_string_append_uri_escaped(uri, Options.string(options, "body").ptr, null, 0);
    recipients(uri, options, "cc", "&cc=");
    recipients(uri, options, "bcc", "&bcc=");

    // The frontend resolves attachment FDs to paths, though the XML says URIs.
    // Preserve each value as one escaped, GTK-compatible attachment parameter.
    if (c.g_variant_lookup_value(options, "attachments", @ptrCast("as"))) |files| {
        defer c.g_variant_unref(files);
        for (0..c.g_variant_n_children(files)) |i| {
            var file: String = undefined;
            c.g_variant_get_child(files, i, "&s", &file);
            _ = c.g_string_append(uri, "&attachment=");
            _ = c.g_string_append_uri_escaped(uri, file, null, 0);
        }
    }

    const context = c.g_app_launch_context_new();
    defer c.g_object_unref(context);
    const token = Options.string(options, "activation_token");
    if (token.len != 0) c.g_app_launch_context_setenv(context, "XDG_ACTIVATION_TOKEN", token.ptr);
    var uris = c.GList{ .data = uri.*.str };
    return c.g_app_info_launch_uris(app, &uris, context, null) != 0;
}

fn compose(portal: *c.Email, call: *c.GDBusMethodInvocation, _: String, _: String, _: String, options: *c.GVariant, _: ?*anyopaque) callconv(.c) c_int {
    const response: c_uint = if (launch(options)) 0 else 2;
    c.email_complete_compose_email(portal, call, response, c.g_variant_new_array(@ptrCast("{sv}"), null, 0));
    return 1;
}

pub fn exportPortal(bus: *c.GDBusConnection) !*c.GDBusInterfaceSkeleton {
    const portal = c.email_skeleton_new().?;
    errdefer c.g_object_unref(portal);
    _ = c.g_signal_connect_data(portal, "handle-compose-email", @ptrCast(&compose), null, null, 0);
    const skeleton: *c.GDBusInterfaceSkeleton = @ptrCast(@alignCast(portal));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    return skeleton;
}
