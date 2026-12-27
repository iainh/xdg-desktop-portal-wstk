const std = @import("std");
const c = @import("c");
const Options = @import("options.zig");
const Folder = @This();
const Path = std.fs.path;
const Allocator = std.mem.Allocator;

arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
path: [:0]const u8 = "/",
entries: []Entry = &.{},

const Entry = struct {
    name: [:0]const u8,
    path: [:0]const u8,
    dir: bool,
    selected: bool = false,

    fn less(_: void, a: Entry, b: Entry) bool {
        if (a.dir != b.dir) return a.dir;
        return c.strverscmp(a.name.ptr, b.name.ptr) < 0;
    }
};

pub fn load(folder: *Folder, target: []const u8, options: *const Options, hidden: bool) !void {
    var next: Folder = .{};
    errdefer next.arena.deinit();
    const a = next.arena.allocator();
    const resolved = try Path.resolveAlloc(a, &.{ folder.path, target });
    next.path = try a.dupeSentinel(u8, resolved, 0);
    const dir = c.g_dir_open(next.path.ptr, 0, null) orelse return error.CannotOpen;
    defer c.g_dir_close(dir);
    var entries: std.ArrayList(Entry) = .empty;
    while (c.g_dir_read_name(dir)) |raw| {
        const name = std.mem.span(raw);
        if (!hidden and name[0] == '.') continue;
        const path = try Path.joinZ(a, &.{ next.path, name });
        const is_dir = c.g_file_test(path.ptr, c.G_FILE_TEST_IS_DIR) != 0;
        if (!is_dir and (options.directory or !options.matches(name.ptr))) continue;
        try entries.append(a, .{ .name = path[path.len - name.len ..], .path = path, .dir = is_dir });
    }
    next.entries = entries.items;
    std.mem.sort(Entry, next.entries, {}, Entry.less);
    folder.arena.deinit();
    folder.* = next;
}

pub fn exists(path: [:0]const u8) bool {
    return c.g_file_test(path.ptr, c.G_FILE_TEST_EXISTS | c.G_FILE_TEST_IS_SYMLINK) != 0;
}

// Reserve names within the batch too. The caller writes the files, not the portal.
pub fn batch(a: Allocator, dir: []const u8, names: []const []const u8) ![]const [:0]const u8 {
    const paths = try a.alloc([:0]const u8, names.len);
    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (names, paths) |name, *path| {
        path.* = try Path.joinZ(a, &.{ dir, name });
        var i: usize = 1;
        while (used.contains(path.*) or exists(path.*)) : (i += 1) {
            const unique = try std.fmt.allocPrint(a, "{s} ({d}){s}", .{ Path.stem(name), i, Path.extension(name) });
            path.* = try Path.joinZ(a, &.{ dir, unique });
        }
        try used.put(a, path.*, {});
    }
    return paths;
}
