const std = @import("std");
const wstk_build = @import("wstk");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize, .svg = true, .jpeg = true });

    const generate = b.addSystemCommand(&.{
        "sh",       "-ec",
        \\cd "$1"
        \\dir=$(pkg-config --variable=interfaces_dir xdg-desktop-portal)/org.freedesktop.impl.portal
        \\for iface in Settings FileChooser AppChooser Access Account Email DynamicLauncher Notification Inhibit Print Session Request; do
        \\    set -- "$@" "$dir.$iface.xml"
        \\done
        \\shift
        \\exec gdbus-codegen --interface-prefix org.freedesktop.impl.portal. --generate-c-code portal "$@"
        ,
        "generate",
    });
    const generated = generate.addOutputDirectoryArg("dbus");
    const wp = std.mem.trimEnd(u8, b.run(&.{ "pkg-config", "--variable=pkgdatadir", "wayland-protocols" }), "\n");
    const protocols = wstk_build.clientProtocols(b, &.{
        .{ .{ .cwd_relative = b.pathJoin(&.{ wp, "staging/xdg-dialog/xdg-dialog-v1.xml" }) }, "xdg-dialog-v1" },
        .{ .{ .cwd_relative = b.pathJoin(&.{ wp, "unstable/idle-inhibit/idle-inhibit-unstable-v1.xml" }) }, "idle-inhibit-unstable-v1" },
    });
    const tc = b.addTranslateC(.{ .root_source_file = b.path("src/c.h"), .target = target, .optimize = optimize });
    wstk_build.addIncludes(wstk, tc);
    tc.addIncludePath(protocols.include);
    tc.addIncludePath(generated);
    tc.linkSystemLibrary("gio-unix-2.0", .{});
    const c = tc.createModule();
    const toolkit = wstk.module("wstk");
    toolkit.addImport("c", c);
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "c", .module = c }, .{ .name = "wstk", .module = toolkit } },
    });
    mod.linkSystemLibrary("gio-unix-2.0", .{});
    for (protocols.glue) |file| mod.addCSourceFile(.{ .file = file });
    mod.addCSourceFile(.{ .file = generated.path(b, "portal.c") });
    const exe = b.addExecutable(.{ .name = "xdg-desktop-portal-wstk", .root_module = mod });
    b.installArtifact(exe);
    b.installFile("data/wstk.portal", "share/xdg-desktop-portal/portals/wstk.portal");
    const service = "org.freedesktop.impl.portal.desktop.wstk.service";
    const sed = b.addSystemCommand(&.{ "sed", "-e" });
    sed.addDirectoryArg2(b.graph.path(.deployed_prefix, "bin"), .{ .prefix = "s|@bindir@|", .suffix = "|", .make_absolute = true });
    sed.addFileArg(b.path("data/" ++ service ++ ".in"));
    b.getInstallStep().dependOn(&b.addInstallFile(sed.captureStdOut(.{ .basename = service }), "share/dbus-1/services/" ++ service).step);

    const tests = b.step("test", "Test the backend on private session buses");
    for ([_][]const u8{ "tests/settings.py", "tests/compose.py", "tests/notification.py", "tests/inhibit.py" }) |script| {
        const test_cmd = b.addSystemCommand(&.{ "dbus-run-session", "--", "python3" });
        test_cmd.addFileArg(b.path(script));
        test_cmd.addArtifactArg(exe);
        tests.dependOn(&test_cmd.step);
    }

    const chooser = b.addSystemCommand(&.{ "sh", "-eu" });
    chooser.addFileArg(b.path("tests/headless.sh"));
    chooser.addFileArg(b.path("tests/chooser.py"));
    chooser.addArtifactArg(exe);
    b.step("test-ui", "Test portal dialogs in headless WayStep").dependOn(&chooser.step);
}
