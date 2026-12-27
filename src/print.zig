const std = @import("std");
const c = @import("c");
const wstk = @import("wstk");
const ui = wstk.ui;
const Chooser = @import("chooser.zig");
const Options = @import("options.zig");
const files = @import("dialog.zig");
const job = @import("print_job.zig");
const Dialog = @This();
const gpa = std.heap.c_allocator;
const Variant = *c.GVariant;
const Call = *c.GDBusMethodInvocation;
const String = [*:0]const u8;
const str = Options.string;
const eql = std.mem.eql;
const file = "Print to File";
const Paper = struct {
    name: [:0]const u8,
    ppd: [:0]const u8 = "",
    label: [:0]const u8,
    width: f64,
    height: f64,
};
const papers = [_]Paper{
    .{ .name = "iso_a4", .ppd = "A4", .label = "A4", .width = 210, .height = 297 },
    .{ .name = "na_letter", .ppd = "Letter", .label = "Letter", .width = 215.9, .height = 279.4 },
    .{ .name = "na_legal", .ppd = "Legal", .label = "Legal", .width = 215.9, .height = 355.6 },
    .{ .name = "iso_a3", .ppd = "A3", .label = "A3", .width = 297, .height = 420 },
    .{ .name = "iso_a5", .ppd = "A5", .label = "A5", .width = 148, .height = 210 },
};
const labels = blk: {
    var items: [papers.len + 1][]const u8 = undefined;
    for (papers, 0..) |p, i| items[i] = p.label;
    items[papers.len] = "";
    break :blk items;
};
const sides = [_][:0]const u8{ "simplex", "vertical", "horizontal" };
const orientations = [_][:0]const u8{ "portrait", "landscape", "reverse_portrait", "reverse_landscape" };
const setup_orientations = [_][:0]const u8{ "portrait", "landscape", "reverse-portrait", "reverse-landscape" };

pub const Input = struct {
    app: String,
    title: String,
    settings: ?Variant = null,
    setup: ?Variant = null,
    fds: ?*c.GUnixFDList = null,
    index: c_int = -1,
};

pub fn exportPortal(chooser: *Chooser, bus: *c.GDBusConnection) !*c.GDBusInterfaceSkeleton {
    const obj = c.print_skeleton_new().?;
    errdefer c.g_object_unref(obj);
    _ = c.g_signal_connect_data(obj, "handle-prepare-print", @ptrCast(&prepare), chooser, null, 0);
    _ = c.g_signal_connect_data(obj, "handle-print", @ptrCast(&print), chooser, null, 0);
    const skeleton: *c.GDBusInterfaceSkeleton = @ptrCast(@alignCast(obj));
    if (c.g_dbus_interface_skeleton_export(skeleton, bus, "/org/freedesktop/portal/desktop", null) == 0) return error.ExportFailed;
    return skeleton;
}

fn prepare(_: *c.Print, call: Call, path: String, app: String, parent: String, title: String, settings: Variant, setup: Variant, options: Variant, chooser: *Chooser) callconv(.c) c_int {
    chooser.show(call, path, std.mem.span(parent), .{ .print = .{ .app = app, .title = title, .settings = settings, .setup = setup } }, options) catch Chooser.reply(call, 2, null);
    return 1;
}

fn print(_: *c.Print, call: Call, fds: ?*c.GUnixFDList, path: String, app: String, parent: String, title: String, handle: Variant, options: Variant, chooser: *Chooser) callconv(.c) c_int {
    const index = c.g_variant_get_handle(handle);
    if (fds == null or index < 0 or index >= c.g_unix_fd_list_get_length(fds)) {
        Chooser.reply(call, 2, null);
        return 1;
    }
    chooser.show(call, path, std.mem.span(parent), .{ .print = .{ .app = app, .title = title, .fds = fds, .index = index } }, options) catch Chooser.reply(call, 2, null);
    return 1;
}

request: *Chooser.Request,
window: ?*wstk.client.Surface = null,
u: ui.Context,
app: [:0]const u8,
title: [:0]const u8,
accept: []const u8,
settings: ?Variant = null,
setup: ?Variant = null,
fd: c_int = -1,
temp: [*c]u8 = null,
output: [*c]u8 = null,
pending: ?*job.Pending = null,
queues: []const []const u8 = &.{file},
printer: usize = 0,
formats: []const []const u8 = &.{ "pdf", "ps", "svg" },
format: usize = 0,
paper: usize = 0,
paper_labels: [labels.len][]const u8 = labels,
custom: ?Paper = null,
orientation: usize = 0,
duplex: usize = 0,
colour: usize = 0,
copies: ui.TextField,
pages: ui.TextField,
path: ui.TextField,
preview: bool = false,
page: u32 = 1,
shown: u32 = 0,
image: ?*wstk.raster.Image = null,
message: []const u8 = "",

pub fn init(d: *Dialog, r: *Chooser.Request, config: ui.FontConfig, accent: ui.Palette.Accent, in: Input) !void {
    const a = r.arena.allocator();
    const display = r.chooser.display.?;
    const title = try a.dupeSentinel(u8, if (in.title[0] == 0) "Print" else std.mem.span(in.title), 0);
    const app = try a.dupeSentinel(u8, std.mem.span(in.app), 0);
    const accept = try Options.buttonLabel(a, r.options, "accept_label", "Print");
    const u = try ui.Context.init(gpa, &r.chooser.fonts.?, config);
    var field = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height });
    field.editing = .standard;
    d.* = .{ .request = r, .u = u, .app = app, .title = title, .accept = accept, .copies = field, .pages = field, .path = field };
    errdefer d.deinit();
    d.u.theme.palette = .withAccent(accent);
    d.u.clipboard = .{ .ctx = display, .set = files.copy, .request = files.paste };
    d.u.focus = .of("row", 0);
    var token: u32 = 0;
    if (in.fds) |fds| {
        d.fd = c.g_unix_fd_list_get(fds, in.index, null);
        if (d.fd < 0) return error.NoDocument;
        _ = c.g_variant_lookup(r.options, "token", "u", &token);
    }
    const prepared = token != 0 and job.consume(d, token);
    if (prepared) {
        try job.start(d, .spool);
        if (!d.preview) return;
    } else {
        if (in.settings) |s| d.settings = c.g_variant_ref(s);
        if (in.setup) |s| d.setup = c.g_variant_ref(s);
        try d.load();
        job.start(d, .discover) catch {};
    }
    const handler: wstk.client.Handler = .{ .ctx = d, .ui = &d.u, .paint = paint, .overlay = overlay, .input = input, .close = cancel };
    const height = 32 + 9 * (u.theme.metrics.button_height + 9);
    d.window = try display.window(handler, title, "xdg-desktop-portal-wstk", 510, @max(450, height));
    d.window.?.setMinSize(460, height);
}

// GtkPageSetup serializes standard sizes by PPDName and custom sizes by Name.
// GtkPrintSettings instead prefixes a custom name with "custom-".
fn loadPaper(d: *Dialog, s: Variant, setup: bool) !void {
    const a = d.request.arena.allocator();
    const ppd = if (setup) str(s, "PPDName") else "";
    const format = str(s, if (setup) "Name" else "paper-format");
    for (papers, 0..) |p, i| {
        if (if (ppd.len != 0) eql(u8, ppd, p.ppd) else eql(u8, format, p.name)) {
            d.paper = i;
            d.custom = null;
            return;
        }
    }
    var width: f64 = 0;
    var height: f64 = 0;
    if (setup) {
        _ = c.g_variant_lookup(s, "Width", "d", &width);
        _ = c.g_variant_lookup(s, "Height", "d", &height);
    } else {
        width = std.fmt.parseFloat(f64, str(s, "paper-width")) catch return;
        height = std.fmt.parseFloat(f64, str(s, "paper-height")) catch return;
    }
    if (!(width > 0 and height > 0 and std.math.isFinite(width) and std.math.isFinite(height))) return;
    const name = if (ppd.len != 0) try std.fmt.allocPrintSentinel(a, "ppd_{s}", .{ppd}, 0) else if (!setup and std.mem.startsWith(u8, format, "custom-")) format[7..] else format;
    const display = if (setup) str(s, "DisplayName") else "";
    const label = if (display.len != 0) display else try std.fmt.allocPrintSentinel(a, "{d} × {d} mm", .{ width, height }, 0);
    d.custom = .{ .name = if (name.len == 0) "Custom" else name, .ppd = ppd, .label = label, .width = width, .height = height };
    d.paper = papers.len;
    d.paper_labels[d.paper] = label;
}

fn load(d: *Dialog) !void {
    const a = d.request.arena.allocator();
    if (c.g_variant_lookup_value(d.request.options, "supported_output_file_formats", @ptrCast("as"))) |formats| {
        defer c.g_variant_unref(formats);
        var allowed: std.ArrayList([]const u8) = .empty;
        for (0..c.g_variant_n_children(formats)) |i| {
            var name: String = undefined;
            c.g_variant_get_child(formats, i, "&s", &name);
            for (d.formats) |fmt| if (eql(u8, fmt, std.mem.span(name))) try allowed.append(a, fmt);
        }
        if (allowed.items.len == 0) return error.InvalidFormat;
        d.formats = allowed.items;
    }
    var basename: []const u8 = "Print";
    try d.copies.setText(gpa, "1");
    if (d.settings) |s| {
        const copies = str(s, "n-copies");
        if (copies.len > 0) try d.copies.setText(gpa, copies);
        const name = str(s, "output-basename");
        if (Options.validName(name) and name[0] != '.' and std.mem.indexOfAny(u8, name, "\r\n") == null) basename = name;
        for (d.formats, 0..) |fmt, i| if (std.ascii.eqlIgnoreCase(fmt, str(s, "output-file-format"))) {
            d.format = i;
        };
        for (sides, 0..) |value, i| if (eql(u8, value, str(s, "duplex"))) {
            d.duplex = i;
        };
        if (eql(u8, str(s, "use-color"), "false")) d.colour = 1;
        const mode = str(s, "print-pages");
        if (eql(u8, mode, "ranges")) {
            try d.pages.setText(gpa, job.ranges(a, str(s, "page-ranges"), true) catch "");
        } else if (eql(u8, mode, "current") or eql(u8, mode, "selection")) {
            try d.pages.setText(gpa, mode);
        }
        try d.loadPaper(s, false);
        for (orientations, 0..) |value, i| if (eql(u8, value, str(s, "orientation"))) {
            d.orientation = i;
        };
    }
    if (d.setup) |s| {
        try d.loadPaper(s, true);
        for (setup_orientations, 0..) |value, i| if (eql(u8, value, str(s, "Orientation"))) {
            d.orientation = i;
        };
    }
    // A sandbox cannot supply an arbitrary host destination (e.g. an autostart file).
    const home = wstk.gnustep_paths.homeDir(d.request.chooser.env);
    try d.path.setText(gpa, try std.fmt.allocPrint(a, "{s}/{s}.{s}", .{ home, basename, d.formats[d.format] }));
}

pub fn deinit(d: *Dialog) void {
    if (d.pending) |p| p.stop();
    if (d.window) |w| w.destroy();
    if (d.fd >= 0) _ = c.close(d.fd);
    if (d.temp != null) _ = c.unlink(d.temp);
    c.g_free(d.temp);
    c.g_free(d.output);
    if (d.settings) |v| c.g_variant_unref(v);
    if (d.setup) |v| c.g_variant_unref(v);
    if (d.image) |img| img.release();
    d.copies.deinit(gpa);
    d.pages.deinit(gpa);
    d.path.deinit(gpa);
    d.u.deinit();
}

fn confirm(d: *Dialog, preview: bool) !void {
    const a = d.request.arena.allocator();
    const copies = std.fmt.parseInt(u16, d.copies.text.items, 10) catch 0;
    if (d.printer != 0 and (copies < 1 or copies > 999)) return error.InvalidCopies;
    // Only the application knows which page is current or what is selected.
    const mode = if (d.settings) |v| str(v, "print-pages") else "";
    const app_pages = (eql(u8, mode, "current") or eql(u8, mode, "selection")) and eql(u8, mode, d.pages.text.items);
    const direct_file = d.printer == 0 and d.fd >= 0;
    const pages = if (app_pages or direct_file) "" else job.ranges(a, d.pages.text.items, false) catch return error.InvalidPages;
    var s: c.GVariantDict = undefined;
    c.g_variant_dict_init(&s, d.settings);
    var building = true;
    errdefer if (building) c.g_variant_dict_clear(&s);
    const queue = try a.dupeSentinel(u8, d.queues[d.printer], 0);
    c.g_variant_dict_insert(&s, "printer", "s", queue.ptr);
    _ = c.g_variant_dict_remove(&s, "output-uri");
    _ = c.g_variant_dict_remove(&s, "output-file-format");
    if (d.printer == 0) {
        const path = try a.dupeSentinel(u8, d.path.text.items, 0);
        if (!std.fs.path.isAbsolute(path) or !Options.validName(std.fs.path.basename(path))) return error.InvalidPath;
        if (c.g_file_test(path.ptr, c.G_FILE_TEST_EXISTS) != 0) return error.Exists;
        const uri = c.g_filename_to_uri(path.ptr, null, null) orelse return error.InvalidPath;
        defer c.g_free(uri);
        c.g_variant_dict_insert(&s, "output-uri", "s", uri);
        c.g_variant_dict_insert(&s, "output-file-format", "s", (try a.dupeSentinel(u8, d.formats[d.format], 0)).ptr);
    }
    c.g_variant_dict_insert(&s, "n-copies", "s", (try std.fmt.allocPrintSentinel(a, "{d}", .{if (copies < 1 or copies > 999) @as(u16, 1) else copies}, 0)).ptr);
    if (!app_pages) c.g_variant_dict_insert(&s, "print-pages", "s", @as(String, if (pages.len == 0) "all" else "ranges"));
    c.g_variant_dict_insert(&s, "page-ranges", "s", pages.ptr);
    c.g_variant_dict_insert(&s, "use-color", "s", @as(String, if (d.colour == 0) "true" else "false"));
    c.g_variant_dict_insert(&s, "duplex", "s", sides[d.duplex].ptr);
    c.g_variant_dict_insert(&s, "orientation", "s", orientations[d.orientation].ptr);
    const custom = d.paper == papers.len;
    const paper = if (custom) d.custom.? else papers[d.paper];
    if (custom) {
        c.g_variant_dict_insert(&s, "paper-format", "s", (try std.fmt.allocPrintSentinel(a, "custom-{s}", .{paper.name}, 0)).ptr);
        c.g_variant_dict_insert(&s, "paper-width", "s", (try std.fmt.allocPrintSentinel(a, "{d}", .{paper.width}, 0)).ptr);
        c.g_variant_dict_insert(&s, "paper-height", "s", (try std.fmt.allocPrintSentinel(a, "{d}", .{paper.height}, 0)).ptr);
    } else {
        c.g_variant_dict_insert(&s, "paper-format", "s", paper.name.ptr);
        _ = c.g_variant_dict_remove(&s, "paper-width");
        _ = c.g_variant_dict_remove(&s, "paper-height");
    }
    const settings = c.g_variant_ref_sink(c.g_variant_dict_end(&s)).?;
    building = false;
    if (d.settings) |old| c.g_variant_unref(old);
    d.settings = settings;
    d.preview = preview;
    if (d.fd >= 0) return job.start(d, .spool);
    const token = try job.remember(d, settings, preview);
    var setup: c.GVariantDict = undefined;
    c.g_variant_dict_init(&setup, d.setup);
    _ = c.g_variant_dict_remove(&setup, "Name");
    _ = c.g_variant_dict_remove(&setup, "PPDName");
    if (paper.ppd.len > 0) c.g_variant_dict_insert(&setup, "PPDName", "s", paper.ppd.ptr) else c.g_variant_dict_insert(&setup, "Name", "s", paper.name.ptr);
    c.g_variant_dict_insert(&setup, "DisplayName", "s", paper.label.ptr);
    c.g_variant_dict_insert(&setup, "Width", "d", paper.width);
    c.g_variant_dict_insert(&setup, "Height", "d", paper.height);
    c.g_variant_dict_insert(&setup, "Orientation", "s", setup_orientations[d.orientation].ptr);
    for ([_]String{ "MarginTop", "MarginBottom", "MarginLeft", "MarginRight" }) |k| {
        var margin: f64 = 0;
        if (c.g_variant_dict_lookup(&setup, k, "d", &margin) == 0 or margin < 0 or !std.math.isFinite(margin)) {
            const bottom = d.paper < 3 and c.g_strcmp0(k, "MarginBottom") == 0;
            c.g_variant_dict_insert(&setup, k, "d", @as(f64, if (bottom) 14.224 else 6.35));
        }
    }
    var dict: c.GVariantDict = undefined;
    c.g_variant_dict_init(&dict, null);
    c.g_variant_dict_insert_value(&dict, "settings", settings);
    c.g_variant_dict_insert_value(&dict, "page-setup", c.g_variant_dict_end(&setup));
    c.g_variant_dict_insert(&dict, "token", "u", token);
    d.request.finish(c.g_variant_dict_end(&dict));
}

fn deliver(d: *Dialog) !void {
    if (d.output == null) return job.start(d, .submit);
    // Never overwrite a file that appeared between confirmation and delivery.
    d.request.respond(if (c.link(d.temp, d.output) == 0) 0 else 2, null);
}

pub fn completed(d: *Dialog, phase: job.Phase, ok: bool, data: []const u8) !void {
    switch (phase) {
        .discover => {
            const a = d.request.arena.allocator();
            var queues: std.ArrayList([]const u8) = .empty;
            try queues.append(a, file);
            var lines = std.mem.tokenizeScalar(u8, data, '\n');
            while (ok) {
                const line = lines.next() orelse break;
                const name = line[0 .. std.mem.indexOfAny(u8, line, " \t") orelse continue];
                if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) continue;
                if (d.settings) |s| if (eql(u8, name, str(s, "printer"))) {
                    d.printer = queues.items.len;
                };
                try queues.append(a, try a.dupe(u8, name));
            }
            d.queues = queues.items;
        },
        .spool => {
            if (!ok) return error.Spool;
            if (!d.preview) return d.deliver();
            try job.start(d, .render);
        },
        .submit => return d.request.respond(if (ok) 0 else 2, null),
        .render => {
            // Only decode the fixed-size PNG requested from the sandbox.
            const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x03\x00\x00\x00\x04\x00";
            const image = if (ok and std.mem.startsWith(u8, data, png)) wstk.raster.decodeImage(gpa, data, .{}) catch null else null;
            if (image) |img| {
                if (d.image) |old| old.release();
                d.image = img;
                d.shown = d.page;
                d.message = "";
            } else if (d.image != null) {
                d.page = d.shown;
                d.message = "No more pages";
            } else d.message = "Preview unavailable for this document.";
        },
    }
    if (d.window) |w| w.redraw();
}

fn paint(ctx: *anyopaque, pt: *ui.Paint) ?ui.Rect {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    d.u.begin(.none, pt.surface());
    _ = d.pass() catch {};
    d.u.end();
    d.u.changed = false;
    return null;
}

fn overlay(ctx: *anyopaque, pt: *ui.Paint) ?ui.Rect {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    return d.u.overlay(pt.surface());
}

fn cancel(ctx: *anyopaque) void {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    d.request.finish(null);
}

fn input(ctx: *anyopaque, ev: wstk.client.Input) void {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    const event = wstk.client.uiEvent(&d.u, ev) orelse return;
    d.u.begin(event, null);
    const action = d.pass() catch .none;
    d.u.end();
    d.window.?.redrawAfter(&d.u, event);
    if (action == .none) return;
    d.window.?.redraw();
    switch (action) {
        .none => unreachable,
        .cancel => cancel(d),
        .previous, .next => {
            d.page = if (action == .previous) d.page - 1 else d.page + 1;
            job.start(d, .render) catch {
                d.page = d.shown;
                d.message = "Cannot render page.";
            };
        },
        .accept, .preview => {
            if (d.preview) return d.deliver() catch d.request.respond(2, null);
            d.confirm(action == .preview) catch |err| {
                d.message = switch (err) {
                    error.InvalidCopies => "Enter 1 to 999 copies.",
                    error.InvalidPages => "Enter page numbers or ranges, such as 1,3-5.",
                    error.InvalidPath => "Enter a full file path.",
                    error.Exists => "That file already exists. Choose a new name.",
                    else => return d.request.respond(2, null),
                };
            };
        },
    }
}

const Action = enum { none, cancel, accept, preview, previous, next };

fn rect(x: i32, y: i32, w: i32, h: i32) ui.Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn pass(d: *Dialog) !Action {
    const u = &d.u;
    const w = d.window.?.width;
    const h = d.window.?.height;
    const bh = u.theme.metrics.button_height;
    const step = bh + 9;
    const bottom = h - bh - 16;
    const key: ui.Key = if (u.event == .key) u.event.key.key else .{ .other = 0 };
    if (key == .escape) return .cancel;
    const busy = d.pending != null;
    u.fill(rect(0, 0, w, h), u.theme.palette.gray);
    if (d.preview) {
        if (d.image) |img| {
            const width = @min(w - 32, @divTrunc((bottom - step - 26) * 3, 4));
            u.image(img, rect(@divTrunc(w - width, 2), 16, width, @divTrunc(width * 4, 3)));
            var buf: [32]u8 = undefined;
            u.label(rect(94, bottom, 54, bh), try std.fmt.bufPrint(&buf, "{d}", .{d.shown}), .{ .alignment = .center });
            if (u.button(.of("prev", 0), rect(16, bottom, 78, bh), "Previous", .{ .enabled = !busy and d.page > 1 }) or (!busy and key == .left and d.page > 1)) return .previous;
            if (u.button(.of("next", 0), rect(148, bottom, 64, bh), "Next", .{ .enabled = !busy }) or (!busy and key == .right)) return .next;
        }
    } else if (!busy or d.pending.?.phase == .discover) {
        const save = d.printer == 0;
        const direct = save and d.fd >= 0;
        const rows = [_][]const u8{ "Destination", if (direct) "Save as" else if (save) "Format" else "Copies", if (save) "Save as" else "Pages", "Paper", "Orientation", if (save) "Pages" else "Colour", "Sides" };
        const count: usize = if (direct) 2 else if (save) 6 else rows.len;
        if (key == .tab) {
            var index: usize = 0;
            for (0..count) |i| if (u.focus == ui.Id.of("row", i)) {
                index = (i + (if (u.event.key.mods.shift) count - 1 else 1)) % count;
            };
            u.focus = .of("row", index);
            u.changed = true;
        }
        for (rows[0..count], 0..) |label, i| {
            const y = 16 + @as(i32, @intCast(i)) * step;
            const id = ui.Id.of("row", i);
            const r = rect(130, y, w - 146, bh);
            u.label(rect(16, y, 110, bh), label, .{});
            switch (i) {
                0 => if (try u.popUp(id, r, &d.printer, .{ .items = d.queues })) {
                    d.message = "";
                    return .none;
                },
                1 => if (direct) {
                    _ = try u.textField(id, &d.path, r, .{});
                } else if (save) {
                    if (try u.popUp(id, r, &d.format, .{ .items = d.formats })) {
                        const path = d.path.text.items;
                        const updated = try std.fmt.allocPrint(gpa, "{s}.{s}", .{ path[0 .. path.len - std.fs.path.extension(path).len], d.formats[d.format] });
                        defer gpa.free(updated);
                        try d.path.setText(gpa, updated);
                    }
                } else {
                    _ = try u.textField(id, &d.copies, r, .{});
                },
                2 => {
                    _ = try u.textField(id, if (save) &d.path else &d.pages, r, .{});
                },
                3 => _ = try u.popUp(id, r, &d.paper, .{ .items = if (d.custom != null) &d.paper_labels else labels[0..papers.len] }),
                4 => _ = try u.popUp(id, r, &d.orientation, .{ .items = &.{ "Portrait", "Landscape", "Reverse portrait", "Reverse landscape" } }),
                5 => if (save) {
                    _ = try u.textField(id, &d.pages, r, .{});
                } else {
                    _ = try u.popUp(id, r, &d.colour, .{ .items = &.{ "Colour", "Monochrome" } });
                },
                6 => _ = try u.popUp(id, r, &d.duplex, .{ .items = &.{ "One-sided", "Two-sided, long edge", "Two-sided, short edge" } }),
                else => unreachable,
            }
        }
        if (u.button(.of("preview", 0), rect(16, bottom, 100, bh), "Preview", .{ .enabled = !busy }) or (!busy and key == .char and key.char == 'p' and u.event.key.mods.ctrl)) return .preview;
    }
    const hint = if (busy) (if (d.pending.?.phase == .discover) "Finding printers…" else "Processing document…") else if (d.preview) str(d.settings.?, "printer") else if (d.printer == 0) "Choose a new file. Existing files won’t be replaced." else "Leave Pages blank for all pages, or enter ranges such as 1,3-5.";
    u.label(rect(16, bottom - step, w - 32, bh), if (d.message.len > 0) d.message else hint, .{ .color = if (d.message.len > 0) .hex(0xa12424) else u.theme.palette.secondary });
    const bw = @min(w - 340, u.buttonWidth(d.accept, 104));
    if (u.button(.of("cancel", 0), rect(w - bw - 116, bottom, 92, bh), "Cancel", .{})) return .cancel;
    if (u.button(.of("accept", 0), rect(w - bw - 16, bottom, bw, bh), d.accept, .{ .default = true, .enabled = !busy }) or (!busy and key == .enter)) return .accept;
    return .none;
}
