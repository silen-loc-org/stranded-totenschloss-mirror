const std = @import("std");

/// The binary is built on one machine and run on another, so its code must not
/// assume the builder's CPU. Zig defaults to the native CPU model, which emitted
/// AVX-512 instructions in std (notably the CA-certificate parser) and crashed
/// with SIGILL on hosts that lack them. Baseline is plain x86-64.
const default_target: std.Target.Query = .{ .cpu_model = .baseline };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});
    const duckdb_dir = b.option(
        []const u8,
        "duckdb-dir",
        "Directory holding the DuckDB static archives (see scripts/fetch-duckdb.sh)",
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

/// Links the vendored DuckDB archives into the binary instead of linking a
/// shared libduckdb.so. The archive order matters: libstdc++ first, then the
/// engine, then the extension archives that plug into it.
///
/// libc stays dynamic on purpose: DuckDB loads the ducklake and httpfs
/// extensions with dlopen, which a fully static binary cannot do.
fn linkDuckDb(b: *std.Build, compile: *std.Build.Step.Compile, duckdb_dir: []const u8) void {
    const dir = if (std.fs.path.isAbsolute(duckdb_dir))
        std.Build.LazyPath{ .cwd_relative = duckdb_dir }
    else
        b.path(duckdb_dir);

    compile.linkLibC();
    compile.addIncludePath(dir);

    const archives = [_][]const u8{
        "libstdc++.a",
        "libduckdb_static.a",
        "libcore_functions_extension.a",
        "libjson_extension.a",
        "libparquet_extension.a",
        "libicu_extension.a",
        "libduckdb_httplib.a",
        "libduckdb_loadable_extensions.a",
    };
    for (archives) |archive| compile.addObjectFile(dir.path(b, archive));

    // The C++ runtime needs an unwinder; Zig ships libunwind for the target.
    compile.linkSystemLibrary("unwind");
}
