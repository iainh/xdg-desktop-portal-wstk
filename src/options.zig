const std = @import("std");
const c = @import("c");
const Options = @This();
const Allocator = std.mem.Allocator;
const Variant = *c.GVariant;
const String = [*:0]const u8;
const eql = std.mem.eql;

pub const Mode = enum { open, save, batch };

mode: Mode,
directory: bool,
multiple: bool,
accept: []const u8,
folder: []const u8,
name: []const u8,
files: []const []const u8 = &.{},
choices: []Choice = &.{},
filters: []Variant = &.{},
labels: [][]const u8 = &.{},
filter: usize = 0,
writable: bool = false,

pub const Choice = struct {
    id: String,
    label: []const u8,
    ids: []String,
    labels: [][]const u8,
    selected: usize = 0,
    checked: bool,
};

pub fn boolean(v: Variant, key: String, default: bool) bool {
    var b: c_int = @intFromBool(default);
    _ = c.g_variant_lookup(v, key, "b", &b);
    return b != 0;
}

pub fn string(v: Variant, key: String) [:0]const u8 {
    var s: String = "";
    _ = c.g_variant_lookup(v, key, "&s", &s);
    return std.mem.span(s);
}

fn bytes(v: Variant) ![]const u8 {
    const s = std.mem.span(c.g_variant_get_bytestring(v));
    if (s.len + 1 != c.g_variant_n_children(v)) return error.InvalidPath;
    return s;
}

fn path(v: Variant, key: String) []const u8 {
    const ay = c.g_variant_lookup_value(v, key, @ptrCast("ay")) orelse return "";
    defer c.g_variant_unref(ay);
    const s = bytes(ay) catch return "";
    return if (std.fs.path.isAbsolute(s)) s else "";
}

pub fn validName(s: []const u8) bool {
    return s.len != 0 and !eql(u8, s, ".") and !eql(u8, s, "..") and std.mem.indexOfAny(u8, s, "/\x00") == null;
}

pub fn buttonLabel(a: Allocator, v: Variant, key: String, fallback: []const u8) ![]const u8 {
    const label = string(v, key);
    const clean = try a.alloc(u8, label.len);
    var n: usize = 0;
    var mnemonic = false;
    for (label) |ch| {
        if (!mnemonic and ch == '_') {
            mnemonic = true;
            continue;
        }
        clean[n] = ch;
        n += 1;
        mnemonic = false;
    }
    return if (n > 0) clean[0..n] else fallback;
}

// Strings borrow the serialized options dictionary for the lifetime of the request.
pub fn parseChoices(a: Allocator, v: Variant) ![]Choice {
    _ = c.g_variant_get_data(v);
    if (c.g_variant_lookup_value(v, "choices", @ptrCast("a(ssa(ss)s)"))) |choices| {
        defer c.g_variant_unref(choices);
        const parsed = try a.alloc(Choice, c.g_variant_n_children(choices));
        for (parsed, 0..) |*choice, i| {
            var id: String = undefined;
            var title: String = undefined;
            var items: Variant = undefined;
            var initial: String = undefined;
            c.g_variant_get_child(choices, i, "(&s&s@a(ss)&s)", &id, &title, &items, &initial);
            defer c.g_variant_unref(items);
            const count = c.g_variant_n_children(items);
            choice.* = .{ .id = id, .label = std.mem.span(title), .ids = try a.alloc(String, count), .labels = try a.alloc([]const u8, count), .checked = eql(u8, std.mem.span(initial), "true") };
            for (choice.ids, 0..) |*item, j| {
                var text: String = undefined;
                c.g_variant_get_child(items, j, "(&s&s)", item, &text);
                choice.labels[j] = std.mem.span(text);
                if (eql(u8, std.mem.span(item.*), std.mem.span(initial))) choice.selected = j;
            }
        }
        return parsed;
    }
    return &.{};
}

pub fn parse(a: Allocator, mode: Mode, v: Variant) !Options {
    const choices = try parseChoices(a, v);
    const folder = path(v, "current_folder");
    const file = if (mode == .save) path(v, "current_file") else "";
    const name = string(v, "current_name");
    const directory = mode == .batch or (mode == .open and boolean(v, "directory", false));
    var o: Options = .{
        .mode = mode,
        .directory = directory,
        .multiple = mode == .open and boolean(v, "multiple", false),
        .accept = try buttonLabel(a, v, "accept_label", if (mode != .open) "Save" else if (directory) "Select" else "Open"),
        .folder = std.fs.path.dirname(file) orelse folder,
        .name = if (file.len != 0) std.fs.path.basename(file) else if (validName(name)) name else "",
        .choices = choices,
    };
    if (mode == .batch) {
        const files = c.g_variant_lookup_value(v, "files", @ptrCast("aay")) orelse return error.MissingFiles;
        defer c.g_variant_unref(files);
        const names = try a.alloc([]const u8, c.g_variant_n_children(files));
        if (names.len == 0) return error.MissingFiles;
        for (names, 0..) |*s, i| {
            const child = c.g_variant_get_child_value(files, i);
            defer c.g_variant_unref(child);
            s.* = try bytes(child.?);
            if (!validName(s.*)) return error.InvalidPath;
        }
        o.files = names;
    }
    if (!directory) {
        const filters = c.g_variant_lookup_value(v, "filters", @ptrCast("a(sa(us))"));
        defer if (filters) |f| c.g_variant_unref(f);
        const current = c.g_variant_lookup_value(v, "current_filter", @ptrCast("(sa(us))"));
        defer if (current) |f| c.g_variant_unref(f);
        const count = if (filters) |f| c.g_variant_n_children(f) else 0;
        o.labels = try a.alloc([]const u8, @max(count, @as(usize, @intFromBool(current != null))));
        o.filters = try a.alloc(Variant, o.labels.len);
        for (o.filters, 0..) |*f, i| {
            f.* = if (count != 0) c.g_variant_get_child_value(filters, i).? else c.g_variant_ref(current).?;
            var text: String = undefined;
            c.g_variant_get_child(f.*, 0, "&s", &text);
            o.labels[i] = std.mem.span(text);
        }
        if (current) |selected| {
            var label: String = undefined;
            c.g_variant_get_child(selected, 0, "&s", &label);
            for (o.labels, 0..) |text, i| {
                if (eql(u8, text, std.mem.span(label))) {
                    o.filter = i;
                    break;
                }
            }
        }
    }
    return o;
}

pub fn deinit(o: *Options) void {
    for (o.filters) |f| c.g_variant_unref(f);
}

pub fn matches(o: *const Options, name: String) bool {
    if (o.filters.len == 0) return true;
    const rules = c.g_variant_get_child_value(o.filters[o.filter], 1);
    defer c.g_variant_unref(rules);
    for (0..c.g_variant_n_children(rules)) |i| {
        var kind: u32 = undefined;
        var pattern: String = undefined;
        c.g_variant_get_child(rules, i, "(u&s)", &kind, &pattern);
        if (kind == 0 and c.fnmatch(pattern, name, 0) == 0) return true;
        if (kind == 1) {
            const mime = c.g_content_type_guess(name, null, 0, null) orelse continue;
            defer c.g_free(mime);
            const p = std.mem.span(pattern);
            if (c.g_content_type_is_a(mime, pattern) != 0 or (std.mem.endsWith(u8, p, "/*") and std.mem.startsWith(u8, std.mem.span(mime), p[0 .. p.len - 1]))) return true;
        }
    }
    return false;
}

pub fn results(o: *const Options, paths: []const [:0]const u8) !Variant {
    var uris: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&uris, @ptrCast("as"));
    errdefer c.g_variant_builder_clear(&uris);
    for (paths) |p| {
        const uri = c.g_filename_to_uri(p.ptr, null, null) orelse return error.InvalidPath;
        defer c.g_free(uri);
        c.g_variant_builder_add(&uris, "s", uri);
    }
    var dict: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&dict, @ptrCast("a{sv}"));
    c.g_variant_builder_add(&dict, "{sv}", "uris", c.g_variant_builder_end(&uris));
    c.g_variant_builder_add(&dict, "{sv}", "writable", c.g_variant_new_boolean(@intFromBool(o.mode != .open or o.writable)));
    if (paths.len != 0 and o.filters.len > 0) c.g_variant_builder_add(&dict, "{sv}", "current_filter", o.filters[o.filter]);
    addChoices(&dict, o.choices);
    return c.g_variant_builder_end(&dict).?;
}

pub fn addChoices(dict: *c.GVariantBuilder, answers: []const Choice) void {
    var choices: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&choices, @ptrCast("a(ss)"));
    for (answers) |ch| {
        const answer: String = if (ch.ids.len > 0) ch.ids[ch.selected] else if (ch.checked) "true" else "false";
        c.g_variant_builder_add(&choices, "(ss)", ch.id, answer);
    }
    c.g_variant_builder_add(dict, "{sv}", "choices", c.g_variant_builder_end(&choices));
}
