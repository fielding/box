const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // SQLite C library
    const sqlite_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sqlite_mod.addIncludePath(b.path("vendor/sqlite"));
    sqlite_mod.addCSourceFile(.{
        .file = b.path("vendor/sqlite/sqlite3.c"),
        .flags = &.{
            "-DSQLITE_ENABLE_FTS5",
            "-DSQLITE_ENABLE_JSON1",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
        },
    });
    const sqlite = b.addLibrary(.{
        .name = "sqlite3",
        .root_module = sqlite_mod,
        .linkage = .static,
    });

    // Main library module
    const lib_mod = b.addModule("box", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = true,
    });
    lib_mod.addIncludePath(b.path("vendor/sqlite"));

    // Executable
    const exe = b.addExecutable(.{
        .name = "box",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "box", .module = lib_mod },
            },
        }),
    });
    exe.root_module.addIncludePath(b.path("vendor/sqlite"));
    exe.root_module.linkLibrary(sqlite);
    b.installArtifact(exe);

    // Run step
    const run_step = b.step("run", "Run box");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Test step. Tests live in src/tests.zig (imported by root.zig). CLI
    // tests shell out to the installed binary via the BOX_BIN env var.
    const lib_tests = b.addTest(.{ .root_module = lib_mod });
    lib_tests.root_module.linkLibrary(sqlite);
    const run_lib_tests = b.addRunArtifact(lib_tests);
    run_lib_tests.setEnvironmentVariable("BOX_BIN", b.getInstallPath(.bin, "box"));
    run_lib_tests.step.dependOn(b.getInstallStep());
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_lib_tests.step);
}
