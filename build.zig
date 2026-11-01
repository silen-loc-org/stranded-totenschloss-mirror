const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const duckdb_dir = b.option(
        []const u8,
        "duckdb-dir",
        "Directory holding duckdb.h and libduckdb.so (see scripts/fetch-duckdb.sh)",
    ) orelse "vendor/duckdb/v2.0.0";

    const exe = b.addExecutable(.{
        .name = "totenschloss",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    linkDuckDb(b, exe, duckdb_dir);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run the server").dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    linkDuckDb(b, tests, duckdb_dir);
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);
}

fn linkDuckDb(b: *std.Build, compile: *std.Build.Step.Compile, duckdb_dir: []const u8) void {
    const dir = if (std.fs.path.isAbsolute(duckdb_dir))
        std.Build.LazyPath{ .cwd_relative = duckdb_dir }
    else
        b.path(duckdb_dir);

    compile.linkLibC();
    compile.addIncludePath(dir);
    compile.addLibraryPath(dir);
    compile.linkSystemLibrary("duckdb");
    // Lets the binary find libduckdb.so next to where it was built.
    compile.addRPath(dir);
}
