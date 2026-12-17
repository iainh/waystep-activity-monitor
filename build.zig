const std = @import("std");
const wstk_build = @import("wstk");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // wlroots protocols WayStep implements, from its tree.
    const waystep = b.dependency("waystep", .{ .target = target, .optimize = optimize });
    // wstk, the WayStep Toolkit: widgets, text, raster images, defaults
    // domains and themes, built from its source tree.
    const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize });
    const datadir = b.option([]const u8, "datadir", "Data directory, relative to the prefix (default: share)") orelse "share";

    // The protocol the activity monitor uses beyond wstk's.
    const protocols = wstk_build.clientProtocols(b, &.{
        .{ waystep.path("protocol/wlr-foreign-toplevel-management-unstable-v1.xml"), "wlr-foreign-toplevel-management-unstable-v1" },
    });

    // One "c" module for the activity monitor and the toolkit, so both
    // see the same C types.
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    wstk_build.addIncludes(wstk, tc);
    tc.addIncludePath(protocols.include);
    const c_mod = tc.createModule();

    // The root helper, which the monitor runs with pkexec when it may not
    // signal or renice a process itself, and the polkit action that lets
    // pkexec run it, which names it by the path it is installed at.
    const helper_path = "libexec/waystep-activity-monitor-helper";
    const build_options = subst(b, b.path("src/build_options.zig.in"), "build_options.zig", &.{
        .{ "@version@", .{ .text = zon.version } },
        .{ "@helper@", deployed(b, helper_path) },
    });
    const build_options_mod = b.createModule(.{ .root_source_file = build_options });
    const helper = b.addExecutable(.{
        .name = "waystep-activity-monitor-helper",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/helper.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug,
            .single_threaded = true,
        }),
    });
    b.getInstallStep().dependOn(&b.addInstallArtifact(helper, .{ .dest_dir = .{ .override = .{ .custom = "libexec" } } }).step);
    const policy = subst(b, b.path("data/org.waystep.activity-monitor.policy.in"), "org.waystep.activity-monitor.policy", &.{
        .{ "@helper@", deployed(b, helper_path) },
    });
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(policy, .{ .custom = datadir }, "polkit-1/actions/org.waystep.activity-monitor.policy").step);

    const toolkit = wstk.module("wstk");
    toolkit.addImport("c", c_mod);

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
    for (protocols.glue) |g| mod.addCSourceFile(.{ .file = g });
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

/// A replacement for `subst`: fixed text, or a path under the deployed
/// prefix.
const Value = union(enum) { text: []const u8, path: std.Build.LazyPath };
const Replacement = struct { []const u8, Value };

fn deployed(b: *std.Build, sub_path: []const u8) Value {
    return .{ .path = b.graph.path(.deployed_prefix, sub_path) };
}

/// `sed -e s:PLACEHOLDER:VALUE:` over `source`, as WayStep's build fills
/// in its build options: a path has its "DIR/../" parts removed.
fn subst(b: *std.Build, source: std.Build.LazyPath, basename: []const u8, replacements: []const Replacement) std.Build.LazyPath {
    const sed = b.addSystemCommand(&.{"sed"});
    for (replacements, 0..) |r, i| switch (r[1]) {
        .text => |text| sed.addArgs(&.{ "-e", b.fmt("s|{s}|{s}|", .{ r[0], text }) }),
        .path => |path| {
            sed.addArg("-e");
            sed.addDirectoryArg2(path, .{
                .prefix = b.fmt("/{s}/{{s|{s}|", .{ r[0], r[0] }),
                .suffix = b.fmt("|;:p{d};s|/[^/][^/]*/\\.\\./|/|;tp{d};}}", .{ i, i }),
                .make_absolute = true,
            });
        },
    };
    sed.addFileArg(source);
    return sed.captureStdOut(.{ .basename = basename });
}
