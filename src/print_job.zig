//! Keep preparation tokens private to the caller. The frontend renders the
//! document after PreparePrint, so the job must outlive its settings window.
const std = @import("std");
const c = @import("c");
const Dialog = @import("print.zig");
const str = @import("options.zig").string;
const gpa = std.heap.c_allocator;
const String = [*:0]const u8;
const Variant = *c.GVariant;

var jobs: std.AutoHashMapUnmanaged(u32, *Token) = .empty;

const Token = struct {
    id: u32,
    owner: String,
    app: String,
    settings: Variant,
    preview: bool,
    timer: c_uint,

    fn expire(t: *Token) callconv(.c) c_int {
        _ = jobs.remove(t.id);
        c.g_free(@constCast(t.owner));
        c.g_free(@constCast(t.app));
        c.g_variant_unref(t.settings);
        gpa.destroy(t);
        return 0;
    }
};

pub fn remember(d: *Dialog, settings: Variant, preview: bool) !u32 {
    var id: u32 = 0;
    while (id == 0 or jobs.contains(id)) {
        if (c.getentropy(&id, @sizeOf(u32)) != 0) return error.NoToken;
    }
    const t = try gpa.create(Token);
    errdefer gpa.destroy(t);
    try jobs.put(gpa, id, t);
    t.* = .{ .id = id, .owner = c.g_strdup(c.g_dbus_method_invocation_get_sender(d.request.call)), .app = c.g_strdup(d.app.ptr), .settings = c.g_variant_ref(settings).?, .preview = preview, .timer = c.g_timeout_add_seconds(300, @ptrCast(&Token.expire), t) };
    return id;
}

pub fn consume(d: *Dialog, id: u32) bool {
    const t = jobs.get(id) orelse return false;
    if (c.g_strcmp0(t.app, d.app.ptr) != 0 or c.g_strcmp0(t.owner, c.g_dbus_method_invocation_get_sender(d.request.call)) != 0) return false;
    d.settings = c.g_variant_ref(t.settings);
    d.preview = t.preview;
    _ = c.g_source_remove(t.timer);
    _ = t.expire();
    return true;
}

pub const Phase = enum { discover, spool, render, submit };

// Callbacks may arrive after Request.Close. Detach them before freeing the dialog.
pub const Pending = struct {
    dialog: ?*Dialog,
    process: *c.GSubprocess,
    phase: Phase,

    pub fn stop(p: *Pending) void {
        p.dialog = null;
        c.g_subprocess_force_exit(p.process);
    }

    fn done(proc: *c.GSubprocess, res: *c.GAsyncResult, p: *Pending) callconv(.c) void {
        defer c.g_object_unref(proc);
        defer gpa.destroy(p);
        var out: ?*c.GBytes = null;
        defer if (out) |bytes| c.g_bytes_unref(bytes);
        const ok = c.g_subprocess_communicate_finish(proc, res, &out, null, null) != 0 and c.g_subprocess_get_successful(proc) != 0;
        const d = p.dialog orelse return;
        d.pending = null;
        var len: usize = 0;
        const data: []const u8 = if (out) |v| blk: {
            const raw = c.g_bytes_get_data(v, &len) orelse break :blk &.{};
            break :blk @as([*]const u8, @ptrCast(raw))[0..len];
        } else &.{};
        d.completed(p.phase, ok, data) catch d.request.respond(2, null);
    }
};

pub fn start(d: *Dialog, phase: Phase) !void {
    const a = d.request.arena.allocator();
    const capture = phase == .discover or phase == .render;
    const stdout: c_uint = if (capture) c.G_SUBPROCESS_FLAGS_STDOUT_PIPE else if (phase == .spool) 0 else c.G_SUBPROCESS_FLAGS_STDOUT_SILENCE;
    const flags = stdout | c.G_SUBPROCESS_FLAGS_STDERR_SILENCE;
    const launcher = c.g_subprocess_launcher_new(flags) orelse return error.Launch;
    defer c.g_object_unref(launcher);
    const p = try gpa.create(Pending);
    errdefer gpa.destroy(p);
    const argv: []const ?String = switch (phase) {
        .discover => &.{ "timeout", "3", "lpstat", "-a", null },
        .spool => blk: {
            // A pipe can only be read once. Keep a private copy for preview and
            // submission. File jobs use the destination directory for atomic linking.
            const uri = str(d.settings.?, "output-uri");
            var fd: c_int = -1;
            if (uri.len != 0) {
                d.output = c.g_filename_from_uri(uri.ptr, null, null) orelse return error.InvalidPath;
                d.temp = c.g_strconcat(d.output, ".XXXXXX", @as(?String, null));
                fd = c.g_mkstemp(d.temp);
            } else fd = c.g_file_open_tmp("wstk-print-XXXXXX", &d.temp, null);
            if (fd < 0) {
                c.g_free(d.temp);
                d.temp = null;
                return error.Spool;
            }
            c.g_subprocess_launcher_take_stdout_fd(launcher, fd);
            c.g_subprocess_launcher_take_stdin_fd(launcher, d.fd);
            d.fd = -1;
            break :blk &.{ "cat", null };
        },
        .render => blk: {
            c.g_subprocess_launcher_set_stdin_file_path(launcher, d.temp);
            const first = try std.fmt.allocPrintSentinel(a, "-dFirstPage={d}", .{d.page}, 0);
            const last = try std.fmt.allocPrintSentinel(a, "-dLastPage={d}", .{d.page}, 0);
            // Never give the document interpreter access to the user's home,
            // session bus, environment or network, even for PostScript input.
            break :blk &.{ "timeout", "12", "bwrap", "--unshare-all", "--die-with-parent", "--clearenv", "--ro-bind", "/usr", "/usr", "--ro-bind", "/lib", "/lib", "--ro-bind-try", "/lib64", "/lib64", "--ro-bind-try", "/etc/ld.so.cache", "/etc/ld.so.cache", "--ro-bind-try", "/etc/fonts", "/etc/fonts", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "/usr/bin/gs", "-q", "-dSAFER", "-dBATCH", "-dNOPAUSE", "-dFIXEDMEDIA", "-dFitPage", "-g768x1024", "-sDEVICE=png16m", "-sstdout=%stderr", "-sOutputFile=%stdout", first.ptr, last.ptr, "-", null };
        },
        .submit => blk: {
            const s = d.settings.?;
            const duplex = str(s, "duplex");
            const sides: String = if (std.mem.eql(u8, duplex, "vertical")) "sides=two-sided-long-edge" else if (std.mem.eql(u8, duplex, "horizontal")) "sides=two-sided-short-edge" else "sides=one-sided";
            const colour: String = if (std.mem.eql(u8, str(s, "use-color"), "false")) "print-color-mode=monochrome" else "print-color-mode=color";
            const format = str(s, "paper-format");
            // confirm() normalizes these dimensions. Never pass a caller's
            // paper name to lp: each -o argument can contain multiple options.
            const paper = if (std.mem.startsWith(u8, format, "custom-"))
                try std.fmt.allocPrintSentinel(a, "media=Custom.{s}x{s}mm", .{ str(s, "paper-width"), str(s, "paper-height") }, 0)
            else
                try std.fmt.allocPrintSentinel(a, "media={s}", .{format[(std.mem.indexOfScalar(u8, format, '_') orelse return error.InvalidPaper) + 1 ..]}, 0);
            const orientation = str(s, "orientation");
            const rotation: String = if (std.mem.eql(u8, orientation, "landscape")) "orientation-requested=4" else if (std.mem.eql(u8, orientation, "reverse_landscape")) "orientation-requested=5" else if (std.mem.eql(u8, orientation, "reverse_portrait")) "orientation-requested=6" else "orientation-requested=3";
            const pages = str(s, "page-ranges");
            var args: std.ArrayList(?String) = .empty;
            try args.appendSlice(a, &.{ "lp", "-d", str(s, "printer").ptr, "-t", d.title.ptr, "-n", str(s, "n-copies").ptr, "-o", sides, "-o", colour, "-o", paper.ptr, "-o", rotation });
            if (pages.len != 0) try args.appendSlice(a, &.{ "-P", (try ranges(a, pages, true)).ptr });
            try queueOptions(a, &args, s);
            try args.appendSlice(a, &.{ "--", d.temp, null });
            break :blk args.items;
        },
    };
    const proc = c.g_subprocess_launcher_spawnv(launcher, @ptrCast(argv.ptr), null) orelse return error.Launch;
    p.* = .{ .dialog = d, .phase = phase, .process = proc };
    d.pending = p;
    c.g_subprocess_communicate_async(proc, null, null, @ptrCast(&Pending.done), p);
}

fn queueOptions(a: std.mem.Allocator, args: *std.ArrayList(?String), s: Variant) !void {
    const choices = [_]struct { key: String, values: []const []const u8, options: []const String }{
        .{ .key = "collate", .values = &.{ "true", "false" }, .options = &.{ "Collate=True", "Collate=False" } },
        .{ .key = "reverse", .values = &.{ "true", "false" }, .options = &.{ "outputorder=reverse", "outputorder=normal" } },
        .{ .key = "quality", .values = &.{ "draft", "low", "normal", "high" }, .options = &.{ "print-quality=3", "print-quality=3", "print-quality=4", "print-quality=5" } },
        .{ .key = "page-set", .values = &.{ "odd", "even", "all" }, .options = &.{ "page-set=odd", "page-set=even", "page-set=all" } },
    };
    for (choices) |choice| {
        const value = str(s, choice.key);
        for (choice.values, choice.options) |v, option| {
            if (std.mem.eql(u8, value, v)) try args.appendSlice(a, &.{ "-o", option });
        }
    }
    for ([_]String{ "default-source", "media-type", "output-bin", "finishings", "number-up", "number-up-layout" }) |key| {
        const value = str(s, key);
        if (value.len == 0 or value.len > 255 or std.mem.indexOfNone(u8, value, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.") != null) continue;
        const option = if (c.g_strcmp0(key, "default-source") == 0) "media-source" else std.mem.span(key);
        try args.appendSlice(a, &.{ "-o", (try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ option, value }, 0)).ptr });
    }
    const dpi = std.fmt.parseInt(u16, str(s, "resolution"), 10) catch 0;
    const x = std.fmt.parseInt(u16, str(s, "resolution-x"), 10) catch dpi;
    const y = std.fmt.parseInt(u16, str(s, "resolution-y"), 10) catch dpi;
    if (x > 0 and y > 0) {
        const resolution = if (x == y) try std.fmt.allocPrintSentinel(a, "printer-resolution={d}dpi", .{x}, 0) else try std.fmt.allocPrintSentinel(a, "printer-resolution={d}x{d}dpi", .{ x, y }, 0);
        try args.appendSlice(a, &.{ "-o", resolution.ptr });
    }
}

// The portal numbers pages from zero; both the dialog and CUPS start at one.
pub fn ranges(a: std.mem.Allocator, text: []const u8, display: bool) ![:0]const u8 {
    if (text.len == 0) return "";
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    var items = std.mem.splitScalar(u8, text, ',');
    while (items.next()) |item| {
        var ends = std.mem.splitScalar(u8, item, '-');
        var first: ?u32 = null;
        while (ends.next()) |part| {
            const digits = std.mem.trim(u8, part, " \t");
            if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null) return error.InvalidPages;
            const value = try std.fmt.parseInt(u31, digits, 10);
            if (!display and value == 0) return error.InvalidPages;
            if (first) |start_page| {
                if (value < start_page or ends.peek() != null) return error.InvalidPages;
                try result.append(a, '-');
            } else if (result.items.len > 0) try result.append(a, ',');
            first = value;
            try result.print(a, "{d}", .{if (display) @as(u32, value) + 1 else value - 1});
        }
    }
    return result.toOwnedSliceSentinel(a, 0);
}
