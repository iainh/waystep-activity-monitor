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

    const opts = b.addOptions();
    opts.addOption([]const u8, "version", zon.version);
    const build_options_mod = opts.createModule();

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
