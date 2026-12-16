const std = @import("std");

/// Libraries the activity monitor and wstk link (pkg-config).
const system_libs = [_][]const u8{
    "wayland-client",
    "xkbcommon",
    "freetype2",
    "fontconfig",
    "libpng",
    "libjpeg",
    // wstk's image decoders (src/render/raster/codec.c).
    "libtiff-4",
    "libwebp",
    "librsvg-2.0",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // wlroots protocols WayStep implements, from its tree.
    const waystep = b.dependency("waystep", .{ .target = target, .optimize = optimize });
    // wstk, the WayStep Toolkit: widgets, text, raster images, defaults
    // domains and themes, built from its source tree.
    const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize });
    const datadir = b.option([]const u8, "datadir", "Data directory, relative to the prefix (default: share)") orelse "share";

    // Client protocol headers and glue code.
    const protocols_dir = b.run(&.{ "pkg-config", "--variable=pkgdatadir", "wayland-protocols" });
    const wp = std.mem.trimEnd(u8, protocols_dir, "\n");
    const proto_dir = b.addWriteFiles();
    const protocols = [_]struct { std.Build.LazyPath, []const u8 }{
        .{ .{ .cwd_relative = b.pathJoin(&.{ wp, "stable/xdg-shell/xdg-shell.xml" }) }, "xdg-shell" },
        .{ .{ .cwd_relative = b.pathJoin(&.{ wp, "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml" }) }, "xdg-decoration-unstable-v1" },
        .{ .{ .cwd_relative = b.pathJoin(&.{ wp, "stable/viewporter/viewporter.xml" }) }, "viewporter" },
        .{ .{ .cwd_relative = b.pathJoin(&.{ wp, "staging/fractional-scale/fractional-scale-v1.xml" }) }, "fractional-scale-v1" },
        .{ .{ .cwd_relative = b.pathJoin(&.{ wp, "staging/cursor-shape/cursor-shape-v1.xml" }) }, "cursor-shape-v1" },
        .{ .{ .cwd_relative = b.pathJoin(&.{ wp, "staging/xdg-activation/xdg-activation-v1.xml" }) }, "xdg-activation-v1" },
        // cursor-shape's glue code refers to the tablet tool interface.
        .{ .{ .cwd_relative = b.pathJoin(&.{ wp, "stable/tablet/tablet-v2.xml" }) }, "tablet-v2" },
        .{ waystep.path("protocol/wlr-foreign-toplevel-management-unstable-v1.xml"), "wlr-foreign-toplevel-management-unstable-v1" },
    };
    var glue: [protocols.len]std.Build.LazyPath = undefined;
    for (protocols, 0..) |p, i| {
        const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        header.addFileArg(p[0]);
        const h = b.fmt("{s}-client-protocol.h", .{p[1]});
        _ = proto_dir.addCopyFile(header.addOutputFileArg(h), h);
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(p[0]);
        glue[i] = code.addOutputFileArg(b.fmt("{s}-protocol.c", .{p[1]}));
    }

    // One "c" module for the activity monitor and the toolkit, so both
    // see the same C types.
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    tc.addIncludePath(proto_dir.getDirectory());
    tc.addIncludePath(wstk.path("src"));
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_mod = tc.createModule();

    const opts = b.addOptions();
    opts.addOption([]const u8, "version", zon.version);
    const build_options_mod = opts.createModule();

    const toolkit = b.createModule(.{
        .root_source_file = wstk.path("src/wstk.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c_mod }},
    });
    for (system_libs) |lib| toolkit.linkSystemLibrary(lib, .{});
    toolkit.addCSourceFile(.{ .file = wstk.path("src/render/raster/codec.c") });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "toolkit", .module = toolkit },
        },
    });
    for (system_libs) |lib| mod.linkSystemLibrary(lib, .{});
    for (glue) |g| mod.addCSourceFile(.{ .file = g });
    const exe = b.addExecutable(.{ .name = "waystep-activity-monitor", .root_module = mod });
    b.installArtifact(exe);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/waystep-activity-monitor.desktop"), .{ .custom = datadir }, "applications/waystep-activity-monitor.desktop").step);
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("data/icons"), .install_dir = .{ .custom = datadir }, .install_subdir = "icons" }).step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run the activity monitor").dependOn(&run_cmd.step);

    // The sampler and the graph are tested on their own too, as they
    // need no display.
    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}

const zon = @import("build.zig.zon");
