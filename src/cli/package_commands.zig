//! `kosm add`, `kosm remove` and `kosm update`. They wrap `zig fetch`, check every fetched
//! package by building it against the config, and keep the user's url and ref in packages.zon.
//! Any failure puts build.zig.zon back as it was; an interrupt (Ctrl-C) midway is not covered.

const std = @import("std");
const Packages = @import("Packages.zig");
const manifest = @import("manifest.zig");
const files = @import("files.zig");
const scripts = @import("scripts.zig");

/// Where a package command works and reports.
pub const Context = @import("Context.zig");

/// The command failed and has said why on stderr.
pub const Failed = Context.Failed;

pub const Error = Failed || std.mem.Allocator.Error || std.Io.Writer.Error;

/// The config's own name in `.dependencies`, which every config needs.
const kosm_name = "kosm";
const manifest_name = "build.zig.zon";
/// What `addConfigProject` installs for `-Dinspect=...`.
const inspector_path = "zig-out/bin/inspect";

/// `kosm add <url>[#ref]`: fetches the package, refuses it when packages.zon already has its name
/// or when it provides nothing kosm uses (an app, adapter, kosmos, base, modifier, palette style
/// or variation family), and records the url and ref in packages.zon. Then builds the script runner, when there are scripts, for their completion.
/// A package installed without kosm add (say, kept only as another package's
/// dependency) is fetched from `url` and recorded, so kosm update follows it from then on.
pub fn add(context: Context, argument: []const u8) Error!void {
    try progress(context, "fetching {s}", .{argument});
    const package = try fetchName(context, splitRef(argument));
    const original = try readManifest(context);
    var packages = try loadPackages(context);
    if (packages.find(package.name) != null) {
        return fail(context, "package '{s}' is already installed; kosm update {s} fetches it again", .{ package.name, package.name });
    }

    errdefer restoreManifest(context, original);
    try save(context, package);
    try check(context, &.{package.name}, &.{package.name});
    try packages.put(context.arena, package);
    try savePackages(context, packages);
    try context.stdout.print("added {s}\n", .{package.name});
    try refreshScripts(context);
}

/// `kosm remove <name>`: deletes the package's entries from build.zig.zon and packages.zon,
/// leaving every other byte of build.zig.zon as it was.
pub fn remove(context: Context, name: []const u8) Error!void {
    if (std.mem.eql(u8, name, kosm_name)) return fail(context, "kosm itself cannot be removed: every config project needs it", .{});
    const original = try readManifest(context);
    const found = manifest.withoutDependency(context.arena, original, name) catch |err| return invalidManifest(context, err);
    const without = found orelse return fail(context, "there is no package '{s}' in {s}", .{ name, manifest_name });
    var packages = try loadPackages(context);

    try writeManifest(context, without);
    errdefer restoreManifest(context, original);
    if (packages.remove(name)) try savePackages(context, packages);
    try context.stdout.print("removed {s}\n", .{name});
}

/// `kosm update [name]`: fetches every package in packages.zon again (or only `name`) at its
/// ref, all at once, and saves those whose content changed; packages whose hash is unchanged
/// keep their pin. When any changed, it checks all of them but kosm itself like `add`, in one
/// build, and deletes the config's `.zig-cache`, which otherwise keeps every build made with the
/// old packages; every executable recompiles against new packages anyway. Then it builds the
/// script runner, when there are scripts, for their completion.
/// Dependencies missing from packages.zon are skipped.
pub fn update(context: Context, name: ?[]const u8) Error!void {
    const packages = try loadPackages(context);
    const original = try readManifest(context);
    const selected: []const Packages.Package = if (name) |only| blk: {
        const index = for (packages.entries.items, 0..) |package, index| {
            if (std.mem.eql(u8, package.name, only)) break index;
        } else return fail(context, "package '{s}' is not in {s}; kosm update only fetches packages added with kosm add", .{ only, Packages.file_name });
        break :blk packages.entries.items[index..][0..1];
    } else blk: {
        for (manifest.dependencyNames(context.arena, original) catch |err| return invalidManifest(context, err)) |installed| {
            if (packages.find(installed) == null) try context.stdout.print("skipped {s}: {s} has no url for it; kosm add <its url> records one\n", .{ installed, Packages.file_name });
        }
        break :blk packages.entries.items;
    };
    if (selected.len == 0) return context.stdout.print("nothing to update: {s} lists no packages\n", .{Packages.file_name});

    const changed = try changedPackages(context, original, selected);
    if (changed.len == 0) {
        if (selected.len == 1) return context.stdout.print("{s} is up to date\n", .{selected[0].name});
        return context.stdout.writeAll("every package is up to date\n");
    }
    errdefer restoreManifest(context, original);
    // `--save` rewrites build.zig.zon, so these run one at a time.
    for (changed) |package| {
        try progress(context, "saving {s}", .{package.name});
        try save(context, package);
    }
    var checked: std.ArrayList([]const u8) = .empty;
    for (selected) |package| {
        // Kosm provides no app, adapter, kosmos or base; the next build checks it.
        if (!std.mem.eql(u8, package.name, kosm_name)) try checked.append(context.arena, package.name);
    }
    var shown: std.ArrayList([]const u8) = .empty;
    for (changed) |package| {
        if (!std.mem.eql(u8, package.name, kosm_name)) try shown.append(context.arena, package.name);
    }
    if (checked.items.len != 0) try check(context, checked.items, shown.items);
    for (changed) |package| try context.stdout.print("updated {s}\n", .{package.name});
    try deleteCache(context);
    try refreshScripts(context);
}

/// Fetches every package in `selected` at once and returns those whose hash differs from the
/// one `manifest_source` pins, or that it does not pin. A package fetched to the same hash has
/// the same contents, so its pin is kept even if its ref moved to another commit.
fn changedPackages(context: Context, manifest_source: [:0]const u8, selected: []const Packages.Package) Error![]const Packages.Package {
    const pinned = manifest.dependencies(context.arena, manifest_source) catch |err| return invalidManifest(context, err);
    if (selected.len == 1) try progress(context, "fetching {s}", .{selected[0].name}) else try progress(context, "fetching {d} packages", .{selected.len});
    const argvs = try context.arena.alloc([]const []const u8, selected.len);
    for (selected, argvs) |package, *argv| argv.* = try context.zigArguments(&.{ "fetch", try package.fetchArgument(context.arena) });
    const results = try context.runAll(argvs);
    var changed: std.ArrayList(Packages.Package) = .empty;
    for (selected, results) |package, result| {
        if (!result.term.success()) return failRun(context, result, "zig fetch could not fetch {s}", .{package.url});
        const hash = std.mem.trim(u8, result.stdout, " \t\r\n");
        const pin = for (pinned) |dependency| {
            if (std.mem.eql(u8, dependency.name, package.name)) break dependency.hash;
        } else null;
        if (pin == null or !std.mem.eql(u8, pin.?, hash)) try changed.append(context.arena, package);
    }
    return changed.items;
}

/// Builds the script runner when the config has scripts, so their completion is current right
/// away. The package command has already succeeded, so a failed build is only a warning.
fn refreshScripts(context: Context) Error!void {
    if (try scripts.buildIfAny(context)) return;
    try context.stderr.writeAll("warning: the script runner did not build, so script completion is out of date; kosm build says why\n");
}

/// `url#ref` split at the last `#`; the name is filled in by `fetchName`.
fn splitRef(argument: []const u8) Packages.Package {
    const hash = std.mem.findScalarLast(u8, argument, '#') orelse return .{ .name = "", .url = argument };
    return .{ .name = "", .url = argument[0..hash], .ref = argument[hash + 1 ..] };
}

/// Fetches `package` without saving it and names it after its manifest name, which leads
/// its package hash (`kosm_kitty-0.1.0-...`).
fn fetchName(context: Context, package: Packages.Package) Error!Packages.Package {
    const result = try context.runZig(&.{ "fetch", try package.fetchArgument(context.arena) });
    if (!result.term.success()) return failRun(context, result, "zig fetch could not fetch {s}", .{package.url});
    const hash = std.mem.trim(u8, result.stdout, " \t\r\n");
    const dash = std.mem.findScalar(u8, hash, '-') orelse
        return fail(context, "{s} has no package name in its hash ({s}); is its build.zig.zon missing .name?", .{ package.url, hash });
    var named = package;
    named.name = hash[0..dash];
    return named;
}

/// `zig fetch --save=<name>`: writes the package's url and hash into build.zig.zon.
fn save(context: Context, package: Packages.Package) Error!void {
    const result = try context.runZig(&.{ "fetch", try context.arena.print("--save={s}", .{package.name}), try package.fetchArgument(context.arena) });
    if (!result.term.success()) return failRun(context, result, "zig fetch could not save {s}", .{package.name});
}

/// Builds the packages in `names` against the config in one build and prints what each of
/// those in `shown` provides; fails when one does not compile there or provides nothing kosm uses.
fn check(context: Context, names: []const []const u8, shown: []const []const u8) Error!void {
    var arguments: std.ArrayList([]const u8) = .empty;
    try arguments.append(context.arena, "build");
    for (names) |name| try arguments.append(context.arena, try context.arena.print("-Dinspect={s}", .{name}));
    if (names.len == 1) try progress(context, "checking {s}", .{names[0]}) else try progress(context, "checking {d} packages", .{names.len});
    if (!try context.runBuild(arguments.items)) {
        if (names.len == 1) return fail(context, "package '{s}' does not build in this config project", .{names[0]});
        return fail(context, "the packages do not all build in this config project; zig's errors above name the failing one's files (zig-pkg/<name>-...)", .{});
    }
    const inspector = try std.Io.Dir.path.join(context.arena, &.{ context.config, inspector_path });
    const result = try context.run(try std.mem.concat(context.arena, []const u8, &.{ &.{inspector}, shown }));
    if (!result.term.success()) {
        try context.stderr.writeAll(result.stderr);
        return error.Failed;
    }
    try context.stdout.writeAll(result.stdout);
}

const RunResult = std.process.RunResult;

/// The config's own Zig cache, relative to the config.
const cache_name = ".zig-cache";

/// Deletes the config's Zig cache, never the global one. Zig's manifests point into it, so it
/// goes whole: a build whose manifest names a deleted output folder fails for good. The update
/// has already succeeded, so a failure is a warning.
fn deleteCache(context: Context) Error!void {
    const path = try std.Io.Dir.path.join(context.arena, &.{ context.config, cache_name });
    std.Io.Dir.cwd().deleteTree(context.io, path) catch |err| {
        try context.stderr.print("warning: cannot delete {s} ({s}); delete it yourself to free its space\n", .{ path, @errorName(err) });
    };
}

fn readManifest(context: Context) Error![:0]const u8 {
    const path = try std.Io.Dir.path.join(context.arena, &.{ context.config, manifest_name });
    return std.Io.Dir.cwd().readFileAllocOptions(context.io, path, context.arena, .limited(max_manifest_size), .of(u8), 0) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail(context, "cannot read {s}: {s}", .{ path, @errorName(err) }),
    };
}

/// A config's manifest is a few dozen lines; this only guards against reading something huge.
const max_manifest_size = 1024 * 1024;

/// Replaces build.zig.zon atomically, keeping its permissions.
fn writeManifest(context: Context, bytes: []const u8) Error!void {
    const path = try std.Io.Dir.path.join(context.arena, &.{ context.config, manifest_name });
    files.replace(context.io, path, bytes) catch |err| return fail(context, "cannot write {s}: {s}", .{ path, @errorName(err) });
}

/// Puts back what build.zig.zon held before the command, after a failure, and says so.
fn restoreManifest(context: Context, original: []const u8) void {
    const path = std.Io.Dir.path.join(context.arena, &.{ context.config, manifest_name }) catch return reportUnrestored(context, error.OutOfMemory);
    files.replace(context.io, path, original) catch |err| return reportUnrestored(context, err);
    // Already failing; a broken stderr leaves nothing else to report to.
    context.stderr.print("reverted: {s} is back as it was, so no package changed\n", .{manifest_name}) catch {};
}

fn reportUnrestored(context: Context, err: anyerror) void {
    // Already failing; a broken stderr leaves nothing else to report to.
    context.stderr.print("error: cannot put {s} back as it was ({s}); check it with git\n", .{ manifest_name, @errorName(err) }) catch {};
}

fn loadPackages(context: Context) Error!Packages {
    const path = try std.Io.Dir.path.join(context.arena, &.{ context.config, Packages.file_name });
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return Packages.load(context.arena, context.io, path, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ParseZon => {
            try context.stderr.print("{f}\n", .{diagnostics.fmt(path)});
            return error.Failed;
        },
        else => fail(context, "cannot read {s}: {s}", .{ path, @errorName(err) }),
    };
}

fn savePackages(context: Context, packages: Packages) Error!void {
    const path = try std.Io.Dir.path.join(context.arena, &.{ context.config, Packages.file_name });
    packages.save(context.io, path) catch |err| return fail(context, "cannot write {s}: {s}", .{ path, @errorName(err) });
}

fn invalidManifest(context: Context, err: manifest.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => fail(context, "{s} in {s} is not valid; zig build says why", .{ manifest_name, context.config }),
    };
}

/// Says on stderr what the command starts doing now, at once: fetches and builds take seconds,
/// while results wait until the command has succeeded.
fn progress(context: Context, comptime format: []const u8, arguments: anytype) Error!void {
    try context.stdout.flush();
    try context.stderr.print(format ++ "\n", arguments);
    try context.stderr.flush();
}

fn fail(context: Context, comptime format: []const u8, arguments: anytype) Error {
    return context.fail(format, arguments);
}

/// Prints what the failing `zig` said, then the error.
fn failRun(context: Context, result: RunResult, comptime format: []const u8, arguments: anytype) Error {
    context.stderr.writeAll(result.stderr) catch |err| return err;
    return fail(context, format, arguments);
}

const testing = std.testing;

test "a ref is split off at the last #" {
    const with_ref = splitRef("git+https://example.com/x#main");
    try testing.expectEqualStrings("git+https://example.com/x", with_ref.url);
    try testing.expectEqualStrings("main", with_ref.ref.?);
    const without_ref = splitRef("file:///x.tar");
    try testing.expectEqualStrings("file:///x.tar", without_ref.url);
    try testing.expectEqual(null, without_ref.ref);
}

/// A config project in a temp directory, running on this repository's kosm, with tarball
/// packages beside it. Assumes the tests run from the repository root, as `zig build test` does.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// The temp directory's absolute path.
    root: []const u8,
    environ: std.process.Environ.Map,
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,

    /// Shared by every run so the fetched and compiled std stays warm; fetched test packages
    /// land here instead of in ~/.cache/zig.
    const global_cache = ".zig-cache/kosm-test-global-cache";

    fn init(fixture: *Fixture) !void {
        fixture.tmp = testing.tmpDir(.{});
        fixture.arena = .init(testing.allocator);
        const arena = fixture.arena.allocator();
        fixture.root = try fixture.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        const repository = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, ".", arena);
        fixture.environ = try testing.environ.createMap(arena);
        _ = fixture.environ.swapRemove("ZIG_PROGRESS");
        try fixture.environ.put("ZIG_GLOBAL_CACHE_DIR", try std.Io.Dir.path.join(arena, &.{ repository, global_cache }));
        fixture.stdout = .init(arena);
        fixture.stderr = .init(arena);

        const config = try std.Io.Dir.path.join(arena, &.{ fixture.root, "config" });
        const kosm_path = try std.Io.Dir.path.relativeAlloc(arena, repository, null, config, repository);
        try fixture.tmp.dir.createDirPath(testing.io, "config");
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "config/build.zig.zon", .data = try arena.print(
            \\.{{
            \\    .name = .test_config,
            \\    .version = "0.0.0",
            \\    .fingerprint = 0x435328528ec39a09, // Changing this has security and trust implications.
            \\    .minimum_zig_version = "0.17.0",
            \\    .dependencies = .{{
            \\        .kosm = .{{ .path = "{f}" }},
            \\    }},
            \\    .paths = .{{""}},
            \\}}
            \\
        , .{std.zig.fmtString(kosm_path)}) });
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "config/build.zig", .data =
            \\const std = @import("std");
            \\
            \\pub fn build(b: *std.Build) void {
            \\    @import("kosm").addConfigProject(b, @import("build.zig.zon"));
            \\}
            \\
        });
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena.deinit();
        fixture.tmp.cleanup();
    }

    fn context(fixture: *Fixture) Context {
        return .{
            .io = testing.io,
            .arena = fixture.arena.allocator(),
            .config = std.Io.Dir.path.join(fixture.arena.allocator(), &.{ fixture.root, "config" }) catch @panic("OOM"),
            .environ_map = &fixture.environ,
            .stdout = &fixture.stdout.writer,
            .stderr = &fixture.stderr.writer,
        };
    }

    /// Packs a package `name` whose root.zig is `root` into `<name>.tar` and returns its url.
    /// The package imports a stub kosm, which the config replaces with its own.
    fn writePackage(fixture: *Fixture, name: []const u8, fingerprint: u64, root: []const u8) ![]const u8 {
        return fixture.writeArchive(name, name, fingerprint, root, null);
    }

    /// Like `writePackage`, into `<file_stem>.tar`, so two copies of one package can exist. A
    /// package given a `dependency` pins it by url and hash and imports it by name.
    fn writeArchive(fixture: *Fixture, file_stem: []const u8, name: []const u8, fingerprint: u64, root: []const u8, dependency: ?Pin) ![]const u8 {
        const arena = fixture.arena.allocator();
        var archive: std.Io.Writer.Allocating = .init(arena);
        var tar: std.tar.Writer = .{ .underlying_writer = &archive.writer };
        const dependencies = if (dependency) |pinned| try arena.print(" .dependencies = .{{ .{s} = .{{ .url = \"{s}\", .hash = \"{s}\" }} }},", .{ pinned.name, pinned.url, pinned.hash }) else "";
        try tar.writeFileBytes("build.zig.zon", try arena.print(
            \\.{{ .name = .{s}, .version = "0.0.0", .fingerprint = 0x{x}, .minimum_zig_version = "0.17.0",{s} .paths = .{{""}} }}
            \\
        , .{ name, fingerprint, dependencies }), .{});
        const dependency_import = if (dependency) |pinned| try arena.print("    module.addImport(\"{s}\", b.dependency(\"{s}\", .{{}}).module(\"{s}\"));\n", .{ pinned.name, pinned.name, pinned.name }) else "";
        try tar.writeFileBytes("build.zig", try arena.print(
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void {{
            \\    _ = b.standardTargetOptions(.{{}});
            \\    _ = b.standardOptimizeOption(.{{}});
            \\    const module = b.addModule("{s}", .{{ .root_source_file = b.path("root.zig") }});
            \\    module.addImport("kosm", b.createModule(.{{ .root_source_file = b.path("kosm_stub.zig") }}));
            \\{s}}}
            \\
        , .{ name, dependency_import }), .{});
        try tar.writeFileBytes("kosm_stub.zig", "", .{});
        try tar.writeFileBytes("root.zig", root, .{});
        try tar.finishPedantically();
        const file_name = try arena.print("{s}.tar", .{file_stem});
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = archive.written() });
        return arena.print("file://{s}/{s}", .{ fixture.root, file_name });
    }

    /// Fetches package `name` from `url` into the tests' cache and returns how a manifest pins it.
    fn pin(fixture: *Fixture, name: []const u8, url: []const u8) !Pin {
        const fetched = try fixture.context().runZig(&.{ "fetch", url });
        try testing.expect(fetched.term.success());
        return .{ .name = name, .url = url, .hash = std.mem.trim(u8, fetched.stdout, " \t\r\n") };
    }

    /// A config file's contents, or null when it does not exist.
    fn read(fixture: *Fixture, name: []const u8) !?[]const u8 {
        const path = try std.Io.Dir.path.join(fixture.arena.allocator(), &.{ "config", name });
        return fixture.tmp.dir.readFileAlloc(testing.io, path, fixture.arena.allocator(), .limited(max_manifest_size)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |other| other,
        };
    }
};

/// A dependency as a test package's manifest pins it.
const Pin = struct { name: []const u8, url: []const u8, hash: []const u8 };

const adapter_fingerprint = 0xc59db0b428404232;
const empty_fingerprint = 0x63199bcf55242cf4;

fn adapterRoot(comptime adapter_name: []const u8) []const u8 {
    return
    \\const kosm = @import("kosm");
    \\pub const adapter: kosm.Adapter = .{ .name = "
    ++ adapter_name ++
        \\", .extensions = &.{".probe"} };
        \\
    ;
}

const empty_root = "pub const answer = 42;\n";

test "add installs a package, reports what it provides and records its url" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const url = try fixture.writePackage("test_adapter", adapter_fingerprint, adapterRoot("probe"));

    try add(fixture.context(), url);
    try testing.expectEqualStrings("test_adapter provides:\n  adapter  probe\nadded test_adapter\n", fixture.stdout.written());
    try testing.expect(std.mem.find(u8, (try fixture.read("build.zig.zon")).?, ".test_adapter = .{") != null);
    const packages = (try fixture.read(Packages.file_name)).?;
    try testing.expect(std.mem.find(u8, packages, try fixture.arena.allocator().print(".test_adapter = .{{ .url = \"{s}\" }},", .{url})) != null);
}

test "add of a package that provides nothing leaves every file as it was" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const url = try fixture.writePackage("test_empty", empty_fingerprint, empty_root);
    const before = (try fixture.read("build.zig.zon")).?;

    try testing.expectError(error.Failed, add(fixture.context(), url));
    try testing.expect(std.mem.find(u8, fixture.stderr.written(), "package 'test_empty' provides no app, adapter, kosmos, base, modifier, palette style or variation family") != null);
    try testing.expectEqualStrings(before, (try fixture.read("build.zig.zon")).?);
    try testing.expectEqual(null, try fixture.read(Packages.file_name));
}

test "add of an installed name is refused before anything is saved" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const url = try fixture.writePackage("test_adapter", adapter_fingerprint, adapterRoot("probe"));
    try add(fixture.context(), url);
    const installed = (try fixture.read("build.zig.zon")).?;
    const other_url = try fixture.writePackage("test_adapter", adapter_fingerprint, adapterRoot("other"));

    try testing.expectError(error.Failed, add(fixture.context(), other_url));
    try testing.expect(std.mem.find(u8, fixture.stderr.written(), "package 'test_adapter' is already installed; kosm update test_adapter") != null);
    try testing.expectEqualStrings(installed, (try fixture.read("build.zig.zon")).?);
}

test "add of a package installed without kosm add records its url, so update follows it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const url = try fixture.writePackage("test_adapter", adapter_fingerprint, adapterRoot("probe"));
    try add(fixture.context(), url);
    try fixture.tmp.dir.deleteFile(testing.io, "config/" ++ Packages.file_name);

    try add(fixture.context(), url);
    const packages = (try fixture.read(Packages.file_name)).?;
    try testing.expect(std.mem.find(u8, packages, try fixture.arena.allocator().print(".test_adapter = .{{ .url = \"{s}\" }},", .{url})) != null);
}

test "remove takes back exactly what add wrote, and refuses kosm and unknown names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const before = (try fixture.read("build.zig.zon")).?;
    try add(fixture.context(), try fixture.writePackage("test_adapter", adapter_fingerprint, adapterRoot("probe")));

    try remove(fixture.context(), "test_adapter");
    try testing.expectEqualStrings(before, (try fixture.read("build.zig.zon")).?);
    try testing.expect(std.mem.find(u8, (try fixture.read(Packages.file_name)).?, "test_adapter") == null);
    try testing.expectError(error.Failed, remove(fixture.context(), "kosm"));
    try testing.expectError(error.Failed, remove(fixture.context(), "test_adapter"));
    try testing.expectEqualStrings(before, (try fixture.read("build.zig.zon")).?);
}

test "update fetches a package again, and a failing check puts build.zig.zon back" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try add(fixture.context(), try fixture.writePackage("test_adapter", adapter_fingerprint, adapterRoot("probe")));
    const added = (try fixture.read("build.zig.zon")).?;

    _ = try fixture.writePackage("test_adapter", adapter_fingerprint, adapterRoot("changed"));
    fixture.stdout.clearRetainingCapacity();
    try update(fixture.context(), null);
    try testing.expectEqualStrings("skipped kosm: packages.zon has no url for it; kosm add <its url> records one\n" ++
        "test_adapter provides:\n  adapter  changed\nupdated test_adapter\n", fixture.stdout.written());
    const updated = (try fixture.read("build.zig.zon")).?;
    try testing.expect(!std.mem.eql(u8, added, updated));

    _ = try fixture.writePackage("test_adapter", adapter_fingerprint, empty_root);
    try testing.expectError(error.Failed, update(fixture.context(), "test_adapter"));
    try testing.expectEqualStrings(updated, (try fixture.read("build.zig.zon")).?);
    try testing.expectError(error.Failed, update(fixture.context(), "kosm"));
}

const second_adapter_fingerprint = 0x21c6164728404232;

test "update checks every package in one build when one changed, then deletes the config's cache" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try add(fixture.context(), try fixture.writePackage("test_adapter", adapter_fingerprint, adapterRoot("probe")));
    try add(fixture.context(), try fixture.writePackage("test_second", second_adapter_fingerprint, adapterRoot("second")));

    _ = try fixture.writePackage("test_second", second_adapter_fingerprint, adapterRoot("changed"));
    fixture.stdout.clearRetainingCapacity();
    fixture.stderr.clearRetainingCapacity();
    try update(fixture.context(), null);
    try testing.expect(std.mem.endsWith(u8, fixture.stdout.written(), "\ntest_second provides:\n  adapter  changed\nupdated test_second\n"));
    try testing.expect(std.mem.find(u8, fixture.stdout.written(), "test_adapter provides:") == null);
    try testing.expect(std.mem.find(u8, fixture.stderr.written(), "fetching 2 packages\nsaving test_second\nchecking 2 packages\n") != null);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "config/" ++ cache_name, .{}));

    const inspector = try std.Io.Dir.path.join(arena, &.{ fixture.root, "config", inspector_path });
    const inspected = try fixture.context().run(&.{ inspector, "test_adapter", "test_second" });
    try testing.expectEqualStrings("test_adapter provides:\n  adapter  probe\ntest_second provides:\n  adapter  changed\n", inspected.stdout);
}

test "an update where no package changed saves and builds nothing, and keeps the cache" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try add(fixture.context(), try fixture.writePackage("test_adapter", adapter_fingerprint, adapterRoot("probe")));
    try add(fixture.context(), try fixture.writePackage("test_second", second_adapter_fingerprint, adapterRoot("second")));
    const added = (try fixture.read("build.zig.zon")).?;

    fixture.stdout.clearRetainingCapacity();
    fixture.stderr.clearRetainingCapacity();
    try update(fixture.context(), null);
    try testing.expect(std.mem.endsWith(u8, fixture.stdout.written(), "every package is up to date\n"));
    try testing.expectEqualStrings("fetching 2 packages\n", fixture.stderr.written());
    try testing.expectEqualStrings(added, (try fixture.read("build.zig.zon")).?);
    try fixture.tmp.dir.access(testing.io, "config/" ++ cache_name, .{});

    fixture.stdout.clearRetainingCapacity();
    try update(fixture.context(), "test_second");
    try testing.expectEqualStrings("test_second is up to date\n", fixture.stdout.written());
}

test "an update with a package that does not compile names its files and puts build.zig.zon back" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try add(fixture.context(), try fixture.writePackage("test_adapter", adapter_fingerprint, adapterRoot("probe")));
    try add(fixture.context(), try fixture.writePackage("test_second", second_adapter_fingerprint, adapterRoot("second")));
    const added = (try fixture.read("build.zig.zon")).?;

    _ = try fixture.writePackage("test_second", second_adapter_fingerprint, "pub const adapter = missing_adapter;\n");
    try testing.expectError(error.Failed, update(fixture.context(), null));
    const stderr = fixture.stderr.written();
    try testing.expect(std.mem.find(u8, stderr, "zig-pkg/test_second-") != null);
    try testing.expect(std.mem.find(u8, stderr, "missing_adapter") != null);
    try testing.expect(std.mem.find(u8, stderr, "the packages do not all build in this config project") != null);
    try testing.expect(std.mem.find(u8, stderr, "fetching 2 packages\nsaving test_second\nchecking 2 packages\n") != null);
    try testing.expect(std.mem.endsWith(u8, stderr, "reverted: build.zig.zon is back as it was, so no package changed\n"));
    try testing.expectEqualStrings(added, (try fixture.read("build.zig.zon")).?);
}

const kosmoi_fingerprint = 0xb0c4401d1234abcd;

/// A package exporting an app writing `~/probe.txt`, a default kosmos and a variant.
const kosmoi_root =
    \\const kosm = @import("kosm");
    \\pub const App = struct {
    \\    size: u8,
    \\    pub fn apply(self: App, output: *kosm.Output) !void {
    \\        try output.template(self, .{ .file = "~/probe.txt", .text = "size kosm.size\n" });
    \\    }
    \\};
    \\pub const Tree = struct { probe: App };
    \\pub const Params = struct { size: u8 = 1 };
    \\pub fn kosmos(params: Params) Tree {
    \\    return .{ .probe = .{ .size = params.size } };
    \\}
    \\pub fn iced() Tree {
    \\    return .{ .probe = .{ .size = 9 } };
    \\}
    \\
;

test "a kosmos from an installed package applies by the package's name" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try add(fixture.context(), try fixture.writePackage("test_kosmoi", kosmoi_fingerprint, kosmoi_root));
    try fixture.tmp.dir.createDirPath(testing.io, "home");
    try fixture.environ.put("HOME", try std.Io.Dir.path.join(arena, &.{ fixture.root, "home" }));
    try fixture.environ.put("XDG_STATE_HOME", try std.Io.Dir.path.join(arena, &.{ fixture.root, "state" }));
    const context = fixture.context();
    const runner = try std.Io.Dir.path.join(arena, &.{ context.config, "zig-out/bin/kosmos" });

    const iced_build = try context.runZig(&.{ "build", "-Dkosmos=test_kosmoi.iced" });
    try testing.expect(iced_build.term.success());
    try testing.expect((try context.run(&.{ runner, "--config", context.config })).term.success());
    try testing.expectEqualStrings("size 9\n", try fixture.tmp.dir.readFileAlloc(testing.io, "home/probe.txt", arena, .limited(64)));

    const default_build = try context.runZig(&.{ "build", "-Dkosmos=test_kosmoi" });
    try testing.expect(default_build.term.success());
    const diff = try context.run(&.{ runner, "--size", "4", "--diff", "--config", context.config });
    try testing.expect(diff.term.success());
    try testing.expect(std.mem.find(u8, diff.stdout, "+size 4") != null);

    const missing = try context.runZig(&.{ "build", "-Dkosmos=test_missing" });
    try testing.expect(!missing.term.success());
    try testing.expect(std.mem.find(u8, missing.stderr, "installed packages: test_kosmoi") != null);
}

const shared_fingerprint = 0x8455f39528404232;
const one_fingerprint = 0x03115a3628404232;
const two_fingerprint = 0x68b756a128404232;

const shared_adapter_root = "pub const adapter = @import(\"test_shared\").adapter;\n";

test "packages pinning different copies of a package fail the build naming them, until the config lists it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const context = fixture.context();
    const first_copy = try fixture.pin("test_shared", try fixture.writeArchive("shared_first", "test_shared", shared_fingerprint, adapterRoot("probe"), null));
    const second_copy = try fixture.pin("test_shared", try fixture.writeArchive("shared_second", "test_shared", shared_fingerprint, adapterRoot("other"), null));
    const two_url = try fixture.writeArchive("test_two", "test_two", two_fingerprint, shared_adapter_root, second_copy);
    try add(context, try fixture.writeArchive("test_one", "test_one", one_fingerprint, shared_adapter_root, first_copy));

    try testing.expectError(error.Failed, add(context, two_url));
    try testing.expect(std.mem.find(u8, fixture.stderr.written(), "packages 'test_two' and 'test_one' pin different copies of package 'test_shared'; add 'test_shared' to this config with kosm add, and both use that one") != null);
    try testing.expect(std.mem.find(u8, (try fixture.read("build.zig.zon")).?, ".test_two") == null);

    try add(context, first_copy.url);
    fixture.stdout.clearRetainingCapacity();
    try add(context, two_url);
    try testing.expectEqualStrings("test_two provides:\n  adapter  probe\nadded test_two\n", fixture.stdout.written());
}

const other_kosm_fingerprint = 0xb9f914d328404232;
const uses_kosm_fingerprint = 0x8ab91c7528404232;
const probe_fingerprint = 0xdc80c92128404232;

test "a package built on its own gives its dependencies its own copy of kosm" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    // The kosm a dependency pins is another copy, here one without `Color`.
    const other_kosm = try fixture.pin("kosm", try fixture.writeArchive("other_kosm", "kosm", other_kosm_fingerprint, "pub const other = true;\n", null));
    const uses_kosm = try fixture.pin("test_uses_kosm", try fixture.writeArchive("test_uses_kosm", "test_uses_kosm", uses_kosm_fingerprint, "pub const Color = @import(\"kosm\").Color;\n", other_kosm));

    const probe = try std.Io.Dir.path.join(arena, &.{ fixture.root, "probe" });
    const repository = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, ".", arena);
    try fixture.tmp.dir.createDirPath(testing.io, "probe");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "probe/build.zig.zon", .data = try arena.print(
        \\.{{
        \\    .name = .test_probe,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0x{x},
        \\    .minimum_zig_version = "0.17.0",
        \\    .dependencies = .{{
        \\        .kosm = .{{ .path = "{f}" }},
        \\        .test_uses_kosm = .{{ .url = "{s}", .hash = "{s}" }},
        \\    }},
        \\    .paths = .{{""}},
        \\}}
        \\
    , .{ probe_fingerprint, std.zig.fmtString(try std.Io.Dir.path.relativeAlloc(arena, repository, null, probe, repository)), uses_kosm.url, uses_kosm.hash }) });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "probe/build.zig", .data = "pub fn build(b: *@import(\"std\").Build) void {\n    @import(\"kosm\").package(b);\n}\n" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "probe/root.zig", .data =
        \\test "the dependency sees this package's kosm" {
        \\    try @import("std").testing.expect(@import("test_uses_kosm").Color == @import("kosm").Color);
        \\}
        \\
    });

    var context = fixture.context();
    context.config = probe;
    const built = try context.runZig(&.{ "build", "test" });
    if (!built.term.success()) std.debug.print("{s}\n", .{built.stderr});
    try testing.expect(built.term.success());
}

test "a missing package offered on a terminal is pinned on yes, as kosm add pins it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    // A folder named as the package, so the offer's url is the folders' prefix and the name.
    try fixture.tmp.dir.createDirPath(testing.io, "official/kosm_probe");
    var folder = try fixture.tmp.dir.openDir(testing.io, "official/kosm_probe", .{});
    defer folder.close(testing.io);
    try folder.writeFile(testing.io, .{ .sub_path = "build.zig.zon", .data = try arena.print(
        \\.{{ .name = .kosm_probe, .version = "0.0.0", .fingerprint = 0x{x}, .minimum_zig_version = "0.17.0", .paths = .{{""}} }}
        \\
    , .{manifest.fingerprint(testing.io, "kosm_probe")}) });
    try folder.writeFile(testing.io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.standardTargetOptions(.{});
        \\    _ = b.standardOptimizeOption(.{});
        \\    const module = b.addModule("kosm_probe", .{ .root_source_file = b.path("root.zig") });
        \\    module.addImport("kosm", b.createModule(.{ .root_source_file = b.path("kosm_stub.zig") }));
        \\}
        \\
    });
    try folder.writeFile(testing.io, .{ .sub_path = "kosm_stub.zig", .data = "" });
    try folder.writeFile(testing.io, .{ .sub_path = "root.zig", .data = adapterRoot("probe") });

    var answers: std.Io.Reader = .fixed("y\n");
    const repositories = try arena.print("{s}/official/", .{fixture.root});
    try @import("missing_packages.zig").offer(fixture.context(), &.{"kosm_probe"}, "kosmoi/site.lua", &answers, repositories);
    try testing.expect(std.mem.startsWith(u8, fixture.stderr.written(), "kosmoi/site.lua names kosm_probe, which is not pinned; add kosm_probe from "));
    try testing.expect(std.mem.find(u8, (try fixture.read("build.zig.zon")).?, ".kosm_probe = .{") != null);
    try testing.expect(std.mem.find(u8, (try fixture.read(Packages.file_name)).?, ".kosm_probe = .{ .url = \"") != null);
    try testing.expect(std.mem.endsWith(u8, fixture.stdout.written(), "added kosm_probe\n"));
}
