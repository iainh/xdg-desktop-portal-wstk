const std = @import("std");
const c = @import("c");
const wstk = @import("wstk");
const ui = wstk.ui;
const client = wstk.client;
const Options = @import("options.zig");
const Folder = @import("folder.zig");
const Request = @import("chooser.zig").Request;
const Dialog = @This();
const gpa = std.heap.c_allocator;
const location_id = ui.Id.of("location", 0);
const name_id = ui.Id.of("name", 0);
const list_id = ui.Id.of("files", 0);
const write_id = ui.Id.of("write", 0);
const filter_id = ui.Id.of("filter", 0);
const hidden_id = ui.Id.of("hidden", 0);

request: *Request,
window: *client.Surface = undefined,
u: ui.Context,
options: Options,
home: []const u8,
places: std.ArrayList(Place) = .empty,
icons: wstk.icon_theme.Lookup,
icon_cache: std.StringHashMapUnmanaged(?*wstk.raster.Image) = .empty,
folder: Folder = .{},
location: ui.TextField,
name: ui.TextField,
new_folder: ui.TextField,
creating: bool = false,
list: ui.Context.ListState = .{},
selected_count: usize = 0,
anchor: ?usize = null,
preview: ?*wstk.raster.Image = null,
hidden: bool = false,
choice_top: usize = 0,
message: []const u8 = "",
confirm: bool = false,

const Place = struct { label: []const u8, path: []const u8, icon: []const u8 };

pub fn init(d: *Dialog, request: *Request, display: *client.Display, fonts: *wstk.font.Library, config: ui.FontConfig, accent: ui.Palette.Accent, options: Options, home: []const u8, title: []const u8) !void {
    const u = try ui.Context.init(gpa, fonts, config);
    const field = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height });
    const chooser = request.chooser;
    const theme = wstk.icon_theme.userTheme(request.arena.allocator(), chooser.io, chooser.env, home) catch "Adwaita";
    d.* = .{
        .request = request,
        .u = u,
        .options = options,
        .home = home,
        .icons = .init(gpa, chooser.io, chooser.env, home, theme, &.{}),
        .location = field,
        .name = field,
        .new_folder = field,
    };
    errdefer d.release();
    d.u.theme.palette = .withAccent(accent);
    d.u.clipboard = .{ .ctx = display, .set = copy, .request = paste };
    d.location.editing = .standard;
    d.name.editing = .standard;
    const a = request.arena.allocator();
    try d.places.append(a, .{ .label = "Home", .path = home, .icon = "user-home" });
    const shortcuts = [_]struct { c.GUserDirectory, []const u8, []const u8 }{
        .{ c.G_USER_DIRECTORY_DESKTOP, "Desktop", "user-desktop" },
        .{ c.G_USER_DIRECTORY_DOCUMENTS, "Documents", "folder-documents" },
        .{ c.G_USER_DIRECTORY_DOWNLOAD, "Downloads", "folder-download" },
        .{ c.G_USER_DIRECTORY_PICTURES, "Pictures", "folder-pictures" },
        .{ c.G_USER_DIRECTORY_MUSIC, "Music", "folder-music" },
        .{ c.G_USER_DIRECTORY_VIDEOS, "Videos", "folder-videos" },
    };
    for (shortcuts) |shortcut| {
        const dir, const label, const image = shortcut;
        const path = if (c.g_get_user_special_dir(dir)) |p| std.mem.span(p) else try std.fs.path.joinZ(a, &.{ home, label });
        if (std.mem.eql(u8, path, home) or c.g_file_test(path.ptr, c.G_FILE_TEST_IS_DIR) == 0) continue;
        try d.places.append(a, .{ .label = label, .path = path, .icon = image });
    }
    try d.places.append(a, .{ .label = "File System", .path = "/", .icon = "drive-harddisk" });
    d.navigate(if (options.folder.len > 0) options.folder else home) catch {
        d.navigate(home) catch try d.navigate("/");
    };
    if (options.mode == .save) {
        try d.name.setText(gpa, options.name);
        d.name.select(std.fs.path.stem(options.name).len, 0);
        d.u.focus = name_id;
    }
    const handler: client.Handler = .{ .ctx = d, .ui = &d.u, .paint = paint, .overlay = overlay, .input = input, .close = cancel };
    const caption = if (title.len > 0) title else switch (options.mode) {
        .open => if (options.directory) "Select Folder" else "Open File",
        .save => "Save File",
        .batch => "Save Files",
    };
    const extra = d.extraHeight();
    d.window = try display.window(handler, caption, "xdg-desktop-portal-wstk", 740, 440 + extra);
    d.window.setMinSize(460, 240 + extra);
}

fn release(d: *Dialog) void {
    d.clearPreview();
    var images = d.icon_cache.valueIterator();
    while (images.next()) |image| if (image.*) |img| img.release();
    d.icons.deinit();
    d.folder.arena.deinit();
    d.location.deinit(gpa);
    d.name.deinit(gpa);
    d.new_folder.deinit(gpa);
    d.u.deinit();
}

pub fn deinit(d: *Dialog) void {
    d.window.destroy();
    d.options.deinit();
    d.release();
}

pub fn copy(ctx: *anyopaque, data: []const u8) void {
    const display: *client.Display = @ptrCast(@alignCast(ctx));
    display.setSelection(.{ .items = &.{ .{ .mime = "text/plain;charset=utf-8", .data = data }, .{ .mime = "text/plain", .data = data } } });
}

pub fn paste(ctx: *anyopaque, u: *ui.Context) void {
    const display: *client.Display = @ptrCast(@alignCast(ctx));
    const mime = if (display.selectionHas("text/plain;charset=utf-8")) "text/plain;charset=utf-8" else "text/plain";
    const data = display.readSelectionNow(mime, 200) orelse return;
    defer gpa.free(data);
    u.received(data);
}

fn navigate(d: *Dialog, target: []const u8) !void {
    try d.folder.load(target, &d.options, d.hidden);
    d.clearPreview();
    d.list = .{};
    d.selected_count = 0;
    d.anchor = null;
    d.message = "";
    d.u.focus = list_id;
    try d.location.setText(gpa, d.folder.path);
    d.location.rect.w = 0; // Fit the new path when the toolbar is laid out.
}

fn clearPreview(d: *Dialog) void {
    if (d.preview) |img| img.release();
    d.preview = null;
}

fn thumbnail(path: [:0]const u8) ?*wstk.raster.Image {
    const mime = c.g_content_type_guess(path.ptr, null, 0, null) orelse return null;
    defer c.g_free(mime);
    if (c.g_str_has_prefix(mime, "image/") == 0 or c.g_file_test(path.ptr, c.G_FILE_TEST_IS_REGULAR) == 0) return null;
    const image = wstk.raster.loadImage(gpa, path, .{ .svg_size = 128 }) catch return null;
    const longest = @max(image.width, image.height);
    if (longest <= 128) return image;
    defer image.release();
    return wstk.raster.scaleImage(image, @max(1, image.width * 128 / longest), @max(1, image.height * 128 / longest)) catch null;
}

fn select(d: *Dialog, index: usize, mods: ui.Mods) !void {
    const entries = d.folder.entries;
    const item = &entries[index];
    const multi = d.options.multiple and item.dir == d.options.directory;
    for (entries) |*e| {
        if (!multi or !mods.ctrl or e.dir != item.dir) e.selected = false;
    }
    if (multi and mods.shift and d.anchor != null) {
        const from = d.anchor.?;
        for (entries[@min(from, index) .. @max(from, index) + 1]) |*e| e.selected = e.dir == d.options.directory;
    } else {
        item.selected = !item.selected;
        d.anchor = index;
    }
    d.selected_count = 0;
    for (entries) |e| d.selected_count += @intFromBool(e.selected);
    d.message = "";
    d.clearPreview();
    if (!item.dir and item.selected) d.preview = thumbnail(item.path);
    if (d.options.mode == .save and !item.dir) try d.name.setText(gpa, item.name);
}

fn selectedFolder(d: *Dialog) ?[:0]const u8 {
    const item = d.folder.entries[d.list.selected orelse return null];
    return if (item.dir and item.selected) item.path else null;
}

fn submit(d: *Dialog) !void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const o = &d.options;
    const dir = d.selectedFolder();
    if (!o.directory and dir != null) return d.navigate(dir.?);
    var paths: std.ArrayList([:0]const u8) = .empty;
    switch (o.mode) {
        .open => {
            for (d.folder.entries) |item| {
                if (item.selected and item.dir == o.directory) try paths.append(a, item.path);
            }
            if (paths.items.len == 0 and o.directory) try paths.append(a, d.folder.path);
            if (paths.items.len == 0) return error.NoFile;
            for (paths.items) |path| {
                if (c.g_file_test(path.ptr, if (o.directory) c.G_FILE_TEST_IS_DIR else c.G_FILE_TEST_IS_REGULAR) == 0) return error.Missing;
            }
        },
        .save => {
            const name = d.name.text.items;
            if (!Options.validName(name)) return error.InvalidName;
            const path = try std.fs.path.joinZ(a, &.{ d.folder.path, name });
            if (c.g_file_test(path.ptr, c.G_FILE_TEST_IS_DIR) != 0) return d.navigate(path);
            if (!d.confirm and Folder.exists(path)) {
                d.confirm = true;
                d.u.focus = null;
                return;
            }
            try paths.append(a, path);
        },
        .batch => {
            const dest = dir orelse d.folder.path;
            if (c.g_file_test(dest.ptr, c.G_FILE_TEST_IS_DIR) == 0) return error.Missing;
            try paths.appendSlice(a, try Folder.batch(a, dest, o.files));
        },
    }
    d.request.finish(try o.results(paths.items));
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
    d.request.respond(1, d.options.results(&.{}) catch null);
}

fn input(ctx: *anyopaque, ev: client.Input) void {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    const event = client.uiEvent(&d.u, ev) orelse return;
    d.u.begin(event, null);
    const action = d.pass() catch .none;
    d.u.end();
    d.window.redrawAfter(&d.u, event);
    if (action == .none) return;
    d.window.redraw();
    switch (action) {
        .none => unreachable,
        .cancel => if (d.creating) {
            d.creating = false;
            d.message = "";
            d.u.focus = list_id;
        } else if (d.confirm) {
            d.confirm = false;
            d.u.focus = name_id;
        } else cancel(d),
        .accept => d.submit() catch |err| {
            d.message = switch (err) {
                error.NoFile => "Select a file first.",
                error.InvalidName => "Enter a file name without a slash.",
                error.Missing => "The selection no longer exists.",
                else => "Cannot open the selection.",
            };
        },
        .go => |target| d.navigate(target) catch {
            d.message = "Cannot open that folder.";
        },
        .create => {
            const name = d.new_folder.text.items;
            if (!Options.validName(name)) {
                d.message = "Enter a folder name without a slash.";
                return;
            }
            const path = std.fs.path.joinZ(gpa, &.{ d.folder.path, name }) catch return;
            defer gpa.free(path);
            if (c.mkdir(path.ptr, 0o777) != 0) {
                d.message = if (Folder.exists(path)) "That name is already in use." else "Cannot create the folder.";
                return;
            }
            d.creating = false;
            d.navigate(path) catch {
                d.message = "Cannot open the new folder.";
            };
        },
    }
}

const Action = union(enum) { none, cancel, accept, create, go: []const u8 };

fn extraHeight(d: *Dialog) i32 {
    const rows = @min(3, d.options.choices.len) + @as(usize, @intFromBool(d.options.mode == .save));
    return @as(i32, @intCast(rows)) * (d.u.theme.metrics.button_height + 8);
}

fn rect(x: i32, y: i32, w: i32, h: i32) ui.Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn pass(d: *Dialog) !Action {
    const u = &d.u;
    const w = d.window.width;
    const h = d.window.height;
    const bh = u.theme.metrics.button_height;
    const pal = u.theme.palette;
    const key: ui.Key = if (u.event == .key) u.event.key.key else .{ .other = 0 };
    if (key == .escape) return .cancel;
    u.fill(rect(0, 0, w, h), pal.gray);
    if (d.confirm or d.creating) {
        if (u.painting()) _ = try d.browser(key);
        const box = ui.Context.dialogRect(rect(0, 0, w, h), @min(w - 40, 440), 168);
        u.dialogBox(box);
        if (d.creating) {
            u.label(rect(box.x + 16, box.y + 14, box.w - 32, bh), "New folder", .{ .font = u.theme.fonts.bold });
            const edit = try u.textField(.of("folder-name", 0), &d.new_folder, rect(box.x + 20, box.y + 50, box.w - 40, bh), .{});
            u.label(rect(box.x + 16, box.y + 82, box.w - 32, bh), d.message, .{ .color = .hex(0xa12424) });
            if (u.button(.of("back", 0), rect(box.x + box.w - 220, box.y + 120, 94, bh), "Cancel", .{})) return .cancel;
            if (u.button(.of("create", 0), rect(box.x + box.w - 116, box.y + 120, 96, bh), "Create", .{ .default = true, .icon = d.actionIcon("folder-new", true) }) or edit == .submitted) return .create;
            return .none;
        }
        u.label(rect(box.x + 16, box.y + 14, box.w - 32, bh), "Replace existing file?", .{ .font = u.theme.fonts.bold });
        u.label(rect(box.x + 16, box.y + 44, box.w - 32, 70), d.name.text.items, .{ .wrap = true });
        if (u.button(.of("back", 0), rect(box.x + box.w - 220, box.y + 120, 94, bh), "Cancel", .{ .default = true }) or key == .enter) return .cancel;
        if (u.button(.of("replace", 0), rect(box.x + box.w - 116, box.y + 120, 96, bh), "Replace", .{ .icon = d.actionIcon("document-save", true) })) return .accept;
        return .none;
    }
    return d.browser(key);
}

fn toggle(d: *Dialog, id: ui.Id, area: ui.Rect, label: []const u8, state: *bool) bool {
    const u = &d.u;
    if (u.focus == id) {
        u.relief(area, .groove);
        if (u.event == .key and u.event.key.key == .char and u.event.key.key.char == ' ') {
            state.* = !state.*;
            u.changed = true;
            return true;
        }
    }
    if (!u.checkBox(id, area, label, state)) return false;
    u.focus = id;
    return true;
}

fn browser(d: *Dialog, key: ui.Key) !Action {
    const u = &d.u;
    const o = &d.options;
    const w = d.window.width;
    const h = d.window.height;
    const bh = u.theme.metrics.button_height;
    const step = bh + 8;
    const bottom = h - bh - 14;
    const pal = u.theme.palette;
    if (key == .char and u.event.key.mods.ctrl) switch (key.char) {
        'l' => {
            u.focus = location_id;
            d.location.select(0, d.location.text.items.len);
            u.changed = true;
            return .none;
        },
        'h' => {
            d.hidden = !d.hidden;
            return .{ .go = d.folder.path };
        },
        'a' => if (u.focus == list_id and o.multiple) {
            d.clearPreview();
            d.selected_count = 0;
            for (d.folder.entries) |*e| {
                e.selected = e.dir == o.directory;
                d.selected_count += @intFromBool(e.selected);
            }
            d.list.selected = null;
            u.changed = true;
            return .none;
        },
        else => {},
    };
    if ((key == .up and u.event.key.mods.alt) or (key == .backspace and u.focus == list_id)) return .{ .go = ".." };
    if (key == .tab) {
        var order: std.ArrayList(ui.Id) = .empty;
        defer order.deinit(gpa);
        try order.appendSlice(gpa, &.{ location_id, list_id, hidden_id });
        if (o.filters.len > 0) try order.append(gpa, filter_id);
        if (o.mode == .save) try order.append(gpa, name_id);
        for (0..o.choices.len) |i| try order.append(gpa, .of("choice", i));
        if (o.mode == .open) try order.append(gpa, write_id);
        const pos = std.mem.indexOfScalar(ui.Id, order.items, u.focus orelse list_id) orelse 0;
        const count = order.items.len;
        u.focus = order.items[(pos + (if (u.event.key.mods.shift) count - 1 else 1)) % count];
        for (0..o.choices.len) |i| {
            if (u.focus == ui.Id.of("choice", i)) d.choice_top = @intCast(@divTrunc(@as(i32, @intCast(i)) * step, u.theme.metrics.row_height));
        }
        u.changed = true;
    }
    const list_y = 14 + step;
    const inline_status = o.filters.len == 0 and o.mode != .batch and w >= 540;
    const options_end = bottom - 10 - @as(i32, if (inline_status) 0 else step);
    const list_end = options_end - step - d.extraHeight();
    var area = rect(14, list_y, w - 28, list_end - list_y - 8);
    const places = rect(area.x, area.y, 132, area.h);
    // The well has a one-pixel border and a shadow only on the top and left.
    const inner = rect(places.x + 2, places.y + 2, places.w - 3, places.h - 3);
    const sidebar = w >= 640 and inner.h >= bh + 1 + @as(i32, @intCast(d.places.items.len)) * (bh + 2);
    if (sidebar) {
        if (u.painting()) {
            const corners = ui.look.Corners.save(u.canvas(), places.x, places.y, places.w, places.h);
            u.fill(places, pal.white);
            ui.look.well(u.canvas(), &pal, places, false);
            const header = rect(inner.x, inner.y, inner.w, bh);
            u.fill(header, pal.menu);
            u.fill(rect(inner.x, inner.y + bh, inner.w, 1), pal.shade);
            u.label(header.cutLeft(2), "Places", .{ .font = u.theme.fonts.bold });
            corners.round(u.canvas(), pal.outline);
        }
        for (d.places.items, 0..) |place, i| {
            const r = rect(inner.x, inner.y + bh + 1 + @as(i32, @intCast(i)) * (bh + 2), inner.w, bh + 2);
            if (std.mem.eql(u8, place.path, d.folder.path)) u.fill(r, pal.selection);
            const img = d.icon(place.icon) orelse d.icon("folder");
            if (u.button(.of("place", i), r, if (img != null) place.label else "", .{ .flat = true, .icon = img })) return .{ .go = place.path };
            if (img == null) u.label(r, place.label, .{});
        }
        area = area.cutLeft(places.w + 8);
    } else if (u.button(.of("home", 0), rect(14, 14, 74, bh), "Home", .{ .icon = d.actionIcon("go-home", true) })) return .{ .go = d.home };
    const up_x: i32 = if (sidebar) 14 else 94;
    const can_up = d.folder.path.len > 1;
    if (u.button(.of("up", 0), rect(up_x, 14, 56, bh), "Up", .{ .enabled = can_up, .icon = d.actionIcon("go-up", can_up) })) return .{ .go = ".." };
    const can_create = o.mode != .open or o.directory;
    const go_x = w - @as(i32, if (can_create) 190 else 70);
    const path_rect = rect(up_x + 64, 14, go_x - up_x - 72, bh);
    if (d.location.rect.w != path_rect.w) {
        // Keep the current folder visible even in a narrow window.
        d.location.rect = path_rect;
        d.location.view_position = 0;
        d.location.select(d.location.anchor, d.location.cursor);
    }
    const location = try u.textField(location_id, &d.location, path_rect, .{});
    if (u.button(.of("go", 0), rect(go_x, 14, 56, bh), "Go", .{ .icon = d.actionIcon("go-next", true) }) or location == .submitted) return .{ .go = d.location.text.items };
    if (can_create and u.button(.of("new", 0), rect(w - 126, 14, 112, bh), "New Folder…", .{ .icon = d.actionIcon("folder-new", true) })) {
        d.creating = true;
        d.message = "";
        try d.new_folder.setText(gpa, "");
        u.focus = .of("folder-name", 0);
        u.changed = true;
        return .none;
    }
    const changed = !std.mem.eql(u8, d.folder.path, d.location.text.items);
    if (d.preview) |img| {
        const width: i32 = @intCast(img.width);
        const height: i32 = @intCast(img.height);
        if (area.h >= height) {
            area.w -= 140;
            u.image(img, rect(w - 142 + @divTrunc(128 - width, 2), list_y + @divTrunc(area.h - height, 2), width, height));
        }
    }
    const mods: ui.Mods = switch (u.event) {
        .press => |p| p.mods,
        .key => |k| k.mods,
        else => .{},
    };
    if (d.list.selected == null and u.focus == list_id and key == .down and d.folder.entries.len > 0) {
        d.list.selected = 0;
        u.event = .none;
        u.changed = true;
        try d.select(0, mods);
    }
    const res = u.list(list_id, area, d.folder.entries.len, &d.list, d, .{ .row_height = @max(24, u.theme.metrics.row_height) });
    if (d.folder.entries.len == 0) u.label(area, if (o.filters.len > 0) "No matching files" else "No items to show", .{ .alignment = .center, .color = pal.secondary });
    if (res.clicked) {
        try d.select(d.list.selected.?, mods);
        if (res.double_clicked and !mods.ctrl and !mods.shift) {
            if (d.selectedFolder()) |p| return .{ .go = p };
            return .accept;
        }
    }
    var y = list_end;
    if (d.toggle(hidden_id, rect(14, y, 154, bh), "Show hidden files", &d.hidden)) return .{ .go = d.folder.path };
    if (o.filters.len > 0) {
        if (try u.popUp(filter_id, rect(180, y, w - 194, bh), &o.filter, .{ .items = o.labels })) return .{ .go = d.folder.path };
    } else if (o.mode == .batch) {
        var buf: [80]u8 = undefined;
        u.label(rect(180, y, w - 194, bh), try std.fmt.bufPrint(&buf, "Save {d} files in the selected folder", .{o.files.len}), .{ .alignment = .right });
    }
    y += step;
    if (o.mode == .save) {
        u.label(rect(14, y, 80, bh), "Save as:", .{});
        const edit = try u.textField(name_id, &d.name, rect(98, y, w - 112, bh), .{});
        if (edit == .edited) {
            d.clearPreview();
            if (d.list.selected) |i| d.folder.entries[i].selected = false;
            d.list.selected = null;
            d.selected_count = 0;
            d.message = "";
        }
        y += step;
    }
    if (o.choices.len > 0) {
        const scroll = u.beginScroll(.of("choices", 0), rect(14, y, w - 28, options_end - y), @as(i32, @intCast(o.choices.len)) * step, &d.choice_top);
        defer u.endScroll(scroll);
        const r = scroll.content;
        for (o.choices, 0..) |*ch, i| {
            const top = r.y + @as(i32, @intCast(i)) * step;
            if (ch.ids.len == 0) {
                _ = d.toggle(.of("choice", i), rect(r.x, top, r.w, bh), ch.label, &ch.checked);
            } else {
                const label = @min(@divTrunc(r.w, 2), @max(84, u.textWidth(null, ch.label) + 18));
                u.label(rect(r.x, top, label, bh), ch.label, .{});
                _ = try u.popUp(.of("choice", i), rect(r.x + label, top, r.w - label, bh), &ch.selected, .{ .items = ch.labels });
            }
        }
    }
    var status: [64]u8 = undefined;
    const count = d.folder.entries.len;
    const hint = if (changed)
        "Press Go to open this location."
    else if (o.directory)
        "Select a folder or use the current folder."
    else if (o.multiple and d.selected_count == 0)
        "Ctrl-click to add items, Shift-click to select a range."
    else if (d.selected_count > 0)
        try std.fmt.bufPrint(&status, "{d} selected", .{d.selected_count})
    else if (count == 1)
        "1 item"
    else
        try std.fmt.bufPrint(&status, "{d} items", .{count});
    const status_area = if (inline_status) rect(180, list_end, w - 190, bh) else rect(10, options_end, w - 20, bh);
    u.label(status_area, if (d.message.len > 0) d.message else hint, .{
        .color = if (d.message.len > 0) .hex(0xa12424) else pal.secondary,
        .alignment = if (inline_status) .right else .left,
    });
    u.fill(rect(14, bottom - 9, w - 28, 1), pal.shade);
    if (o.mode == .open) _ = d.toggle(write_id, rect(14, bottom, 144, bh), "Allow writing", &o.writable);
    const label = if (!o.directory and d.selectedFolder() != null) "Open" else o.accept;
    const enabled = !changed and (o.directory or d.selected_count != 0 or (o.mode == .save and d.name.text.items.len != 0));
    const image = if (o.mode == .open and o.directory) d.actionIcon("dialog-ok", enabled) else null;
    const bw = @min(w - 280, if (image != null) @max(94, u.iconButtonWidth(label, 16, bh)) else u.buttonWidth(label, 94));
    if (u.button(.of("cancel", 0), rect(w - bw - 116, bottom, 94, bh), "Cancel", .{})) return .cancel;
    if (u.button(.of("accept", 0), rect(w - bw - 14, bottom, bw, bh), label, .{ .default = true, .enabled = enabled, .icon = image }) or (key == .enter and !changed)) return .accept;
    return .none;
}

fn actionIcon(d: *Dialog, comptime name: []const u8, enabled: bool) ?*wstk.raster.Image {
    const img = d.icon(name) orelse d.icon(name ++ "-symbolic") orelse return null;
    if (enabled) return img;
    // WSTK dims the button label but leaves the image to the caller.
    const slot = d.icon_cache.getOrPut(d.request.arena.allocator(), "disabled:" ++ name) catch return null;
    if (!slot.found_existing) {
        slot.value_ptr.* = wstk.raster.cloneImage(img) catch null;
        if (slot.value_ptr.*) |copy_img| {
            const pixels = copy_img.pixels();
            var i: usize = 0;
            while (i < pixels.len) : (i += copy_img.channels()) {
                if (copy_img.hasAlpha()) {
                    pixels[i + 3] /= 3;
                } else {
                    const gray: u16 = d.u.theme.palette.gray.r;
                    for (pixels[i..][0..3]) |*channel| channel.* = @intCast((channel.* + 2 * gray) / 3);
                }
            }
        }
    }
    return slot.value_ptr.*;
}

fn icon(d: *Dialog, name: []const u8) ?*wstk.raster.Image {
    if (d.icon_cache.get(name)) |cached| return cached;
    const a = d.request.arena.allocator();
    const key = a.dupe(u8, name) catch return null;
    const slot = d.icon_cache.getOrPut(a, key) catch return null;
    slot.value_ptr.* = null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = d.icons.find(name, 32, &buf) orelse return null;
    slot.value_ptr.* = wstk.raster.loadImage(gpa, path, .{ .svg_size = 32 }) catch null;
    return slot.value_ptr.*;
}

fn fileIcon(d: *Dialog, name: [:0]const u8) ?*wstk.raster.Image {
    const mime = c.g_content_type_guess(name.ptr, null, 0, null) orelse return null;
    defer c.g_free(mime);
    const themed = c.g_content_type_get_icon(mime) orelse return null;
    defer c.g_object_unref(themed);
    if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(themed)), c.g_themed_icon_get_type()) == 0) return null;
    var names = c.g_themed_icon_get_names(@ptrCast(themed));
    while (names[0] != null) : (names += 1) {
        if (d.icon(std.mem.span(names[0]))) |img| return img;
    }
    return null;
}

pub fn drawRow(d: *Dialog, u: *ui.Context, row: ui.Context.Row) void {
    const entry = d.folder.entries[row.index];
    const p = u.theme.palette;
    const r = row.rect;
    if (entry.selected != row.selected) u.fill(r, if (entry.selected) p.selection else p.white);
    const y = @divTrunc(r.h - 14, 2);
    const image = if (entry.dir) d.icon("folder") orelse d.icon("inode-directory") else d.fileIcon(entry.name);
    if (image) |img| {
        u.image(img, rect(7, y - 1, 16, 16));
    } else if (entry.dir) {
        u.fill(rect(7, y, 8, 4), p.accent_bottom);
        u.fill(rect(7, y + 2, 17, 12), p.accent_bottom);
        u.fill(rect(8, y + 4, 15, 9), p.accent_top);
    } else {
        u.fill(rect(9, y, 12, 14), p.outline);
        u.fill(rect(10, y + 1, 10, 12), p.white);
        for (0..3) |i| u.fill(rect(12, y + 4 + 3 * @as(i32, @intCast(i)), 6, 1), p.outline);
    }
    u.label(r.cutLeft(28), entry.name, .{});
}
