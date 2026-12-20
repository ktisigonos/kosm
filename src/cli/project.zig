//! Projects: a folder outside the config (a website's repository, a game's) keeping its kosm
//! files in a `kosm/` folder at its root: its kosmos, `kosm/root.lua`, and the packages it pins,
//! `kosm/kosm.zon`. Kosm builds a project's runner in a folder of its cache keyed by the
//! project's path, a config project generated from those pins, so the project holds no build
//! files and builds the same for anyone, never reading the config.

const std = @import("std");
const Context = @import("Context.zig");
const Packages = @import("Packages.zig");
const manifest = @import("manifest.zig");
const init_command = @import("init.zig");
const scripts = @import("scripts.zig");
const kosm_package = @import("kosm_package");

/// The folder at a project's root holding its kosm files.
pub const folder_name = "kosm";
/// The project's kosmos in its `kosm/` folder, applied when a target names a folder.
pub const script_file = "root.lua";
/// The project's package pins, in its `kosm/` folder.
pub const pins_file = "kosm.zon";
/// The project's kosmos before `kosm/` held it, which kosm now refuses, naming the move.
const old_script_file = "kosm.lua";
/// The name the project's kosmos is applied under in its runner folder.
pub const kosmos_name = "project";
/// The name of a runner folder's manifest, whose fingerprint follows it.
const manifest_name = "kosm_project";
/// A pins file is a few lines per package; anything bigger is not one.
const max_pins_size = 1024 * 1024;

/// A project found from a target.
pub const Project = struct {
    /// The project's absolute root, the folder holding `kosm/`, which `~~/` stands for.
    root: []const u8,
    /// The absolute path of its `kosm/` folder, where its kosmoi and pins are.
    folder: []const u8,
    /// The absolute path of its kosmos.
    script: []const u8,
    /// The absolute path of its `kosm.zon`.
    pins: []const u8,
    /// The absolute folder kosm builds its runner in.
    runner: []const u8,
};

pub const Error = Context.Failed || std.mem.Allocator.Error || std.Io.Writer.Error;

/// Whether `target` names a project by path rather than a kosmos of the config: it starts with
/// `./`, `../`, `/` or `~`, or is exactly `.`.
pub fn isPath(target: []const u8) bool {
    return std.mem.eql(u8, target, ".") or std.mem.startsWith(u8, target, "./") or
        std.mem.startsWith(u8, target, "../") or std.mem.startsWith(u8, target, "/") or
        std.mem.startsWith(u8, target, "~");
}

/// The project `target` names: its root or its `kosm/` folder, giving `kosm/root.lua`, or a
/// kosmos file in its `kosm/` folder, each with `kosm/kosm.zon`. `~` and `~/` start from
/// $HOME, other relative paths from the working directory.
pub fn find(context: Context, environ: *const std.process.Environ.Map, target: []const u8) Error!Project {
    const given = try expandHome(context, environ, target);
    const real = std.Io.Dir.cwd().realPathFileAlloc(context.io, given, context.arena) catch |err|
        return context.fail("cannot open the project {s}: {s}", .{ target, @errorName(err) });
    const stat = std.Io.Dir.cwd().statFile(context.io, real, .{}) catch |err|
        return context.fail("cannot open the project {s}: {s}", .{ target, @errorName(err) });
    const folder = if (stat.kind == .directory) try kosmFolder(context, real) else std.Io.Dir.path.dirname(real).?;
    if (!std.mem.eql(u8, std.Io.Dir.path.basename(folder), folder_name))
        return context.fail("{s} is outside a {s}/ folder; a project keeps its kosmoi in {s}/ at its root, beside {s}/{s}", .{ real, folder_name, folder_name, folder_name, pins_file });
    const script = if (stat.kind == .directory) try std.Io.Dir.path.join(context.arena, &.{ folder, script_file }) else real;
    if (stat.kind == .directory) {
        std.Io.Dir.cwd().access(context.io, script, .{}) catch
            return context.fail("{s} holds no {s}, the kosmos of a project; give the kosmos' file to apply another one", .{ folder, script_file });
    }
    const pins = try std.Io.Dir.path.join(context.arena, &.{ folder, pins_file });
    std.Io.Dir.cwd().access(context.io, pins, .{}) catch
        return context.fail("{s} holds no {s}, pinning the packages the project uses (kosm, kosm_lua and its apps and looks)", .{ folder, pins_file });
    return projectOf(context, environ, folder, script, pins);
}

/// The `kosm/` folder a folder target names: the one inside it, else the folder itself when it
/// is one.
fn kosmFolder(context: Context, folder: []const u8) Error![]const u8 {
    const inside = try std.Io.Dir.path.join(context.arena, &.{ folder, folder_name });
    if (isDirectory(context, inside)) return inside;
    if (std.mem.eql(u8, std.Io.Dir.path.basename(folder), folder_name)) return folder;
    const old = try std.Io.Dir.path.join(context.arena, &.{ folder, old_script_file });
    if (exists(context, old))
        return context.fail("{s} holds {s}, the old place of a project's kosmos; move it to {s}/{s}, and {s} beside it to {s}/{s}", .{ folder, old_script_file, folder_name, script_file, pins_file, folder_name, pins_file });
    return context.fail("{s} holds no {s}/ folder, where a project keeps its kosmos ({s}/{s}) and its pins ({s}/{s})", .{ folder, folder_name, folder_name, script_file, folder_name, pins_file });
}

/// The project the working directory is the root or the `kosm/` folder of, for `kosm add`,
/// `remove` and `update`; null when there is none, or when the `kosm.zon` found is a config's
/// settings (it pins no `.dependencies`).
pub fn inWorkingDirectory(context: Context, environ: *const std.process.Environ.Map) Error!?Project {
    const working = std.Io.Dir.cwd().realPathFileAlloc(context.io, ".", context.arena) catch return null;
    return inFolder(context, environ, working);
}

/// `inWorkingDirectory` run in the absolute folder `working`.
fn inFolder(context: Context, environ: *const std.process.Environ.Map, working: []const u8) Error!?Project {
    const inside = try std.Io.Dir.path.join(context.arena, &.{ working, folder_name });
    const folder = if (isDirectory(context, inside)) inside else if (std.mem.eql(u8, std.Io.Dir.path.basename(working), folder_name)) working else {
        if (try pinsPackages(context, try std.Io.Dir.path.join(context.arena, &.{ working, pins_file })))
            return context.fail("{s} holds {s}, the old place of a project's pins; move it to {s}/{s}, and {s} beside it to {s}/{s}", .{ working, pins_file, folder_name, pins_file, old_script_file, folder_name, script_file });
        return null;
    };
    const pins = try std.Io.Dir.path.join(context.arena, &.{ folder, pins_file });
    if (!try pinsPackages(context, pins)) return null;
    return try projectOf(context, environ, folder, try std.Io.Dir.path.join(context.arena, &.{ folder, script_file }), pins);
}

/// Whether the file at `pins` exists and is a project's pins: it has `.dependencies`.
fn pinsPackages(context: Context, pins: []const u8) Error!bool {
    const source = std.Io.Dir.cwd().readFileAllocOptions(context.io, pins, context.arena, .limited(max_pins_size), .of(u8), 0) catch return false;
    const dependencies = manifest.fieldValue(context.arena, source, "dependencies") catch return false;
    return dependencies != null;
}

fn projectOf(context: Context, environ: *const std.process.Environ.Map, folder: []const u8, script: []const u8, pins: []const u8) Error!Project {
    const root = std.Io.Dir.path.dirname(folder).?;
    return .{ .root = root, .folder = folder, .script = script, .pins = pins, .runner = try runnerFolder(context, environ, root) };
}

fn isDirectory(context: Context, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(context.io, path, .{}) catch return false;
    return stat.kind == .directory;
}

fn exists(context: Context, path: []const u8) bool {
    std.Io.Dir.cwd().access(context.io, path, .{}) catch return false;
    return true;
}

/// Writes the project's runner folder, changing only the files whose bytes differ, so an
/// unchanged project builds nothing: the config's `build.zig`, a `build.zig.zon` of the pins,
/// a `packages.zon` following each pin's url and ref, and the kosmos linked into `kosmoi/`.
pub fn prepare(context: Context, project: Project) Error!void {
    const pins = try readPins(context, project);
    for (manifest.dependencies(context.arena, pins) catch return invalidPins(context, project)) |dependency| {
        if (dependency.path != null) return context.fail("{s}: '{s}' is a .path dependency, which a project's runner folder cannot reach; pin a url (zig fetch of the folder gives one)", .{ project.pins, dependency.name });
    }
    std.Io.Dir.cwd().createDirPath(context.io, try std.Io.Dir.path.join(context.arena, &.{ project.runner, "kosmoi" })) catch |err|
        return context.fail("cannot create {s}: {s}", .{ project.runner, @errorName(err) });
    try writeChanged(context, project.runner, "build.zig", init_command.build_file);
    try writeChanged(context, project.runner, "build.zig.zon", try runnerManifest(context, project, pins));
    try writeChanged(context, project.runner, Packages.file_name, try followed(context, project, pins));
    try linkKosmos(context, project);
}

/// Copies the pins the runner folder's manifest holds after `kosm add`, `remove` or `update`
/// into the project's `kosm.zon`, keeping its other bytes.
pub fn savePins(context: Context, project: Project) Error!void {
    const pins = try readPins(context, project);
    const runner_manifest = try std.Io.Dir.path.join(context.arena, &.{ project.runner, "build.zig.zon" });
    const source = std.Io.Dir.cwd().readFileAllocOptions(context.io, runner_manifest, context.arena, .limited(max_pins_size), .of(u8), 0) catch |err|
        return context.fail("cannot read {s}: {s}", .{ runner_manifest, @errorName(err) });
    const dependencies = (manifest.fieldValue(context.arena, source, "dependencies") catch null) orelse ".{}";
    const updated = manifest.withField(context.arena, pins, "dependencies", dependencies) catch return invalidPins(context, project);
    if (std.mem.eql(u8, updated, pins)) return;
    std.Io.Dir.cwd().writeFile(context.io, .{ .sub_path = project.pins, .data = updated }) catch |err|
        return context.fail("cannot write {s}: {s}", .{ project.pins, @errorName(err) });
}

/// Where a runner's build writes its completion files, and where a project keeps a copy of
/// them in its `kosm/` folder, so the editor file there reads them as a config's does.
const completions_directory = "zig-out/completions";
/// What a project's `kosm/.gitignore` ignores: the copy of its runner's completion files.
const ignore_file = "zig-out/\n";
/// A completion file is a few hundred kilobytes; anything bigger is not one.
const max_completion_size = 64 * 1024 * 1024;

/// Gives the project's `kosm/` folder what an editor completes its kosmoi from: a copy of the
/// completion files `context.config`'s (its runner's) last build wrote, changing only the files
/// whose bytes differ and deleting those the build no longer writes, and the editor files and
/// `.gitignore` where it has none, printing each one created.
pub fn createEditorFiles(context: Context, project: Project) Error!void {
    try copyCompletions(context, project);
    const shown = folder_name ++ "/";
    _ = try scripts.copyEditorFiles(context, project.folder, shown);
    _ = try scripts.createIgnoreFile(context, project.folder, ignore_file, shown);
}

fn copyCompletions(context: Context, project: Project) Error!void {
    const source = try std.Io.Dir.path.join(context.arena, &.{ context.config, completions_directory });
    const destination = try std.Io.Dir.path.join(context.arena, &.{ project.folder, completions_directory });
    var source_dir = std.Io.Dir.cwd().openDir(context.io, source, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return context.fail("cannot read {s}: {s}", .{ source, @errorName(err) }),
    };
    defer source_dir.close(context.io);
    std.Io.Dir.cwd().createDirPath(context.io, destination) catch |err|
        return context.fail("cannot create {s}: {s}", .{ destination, @errorName(err) });
    var walker = try source_dir.walk(context.arena);
    defer walker.deinit();
    while (walker.next(context.io) catch |err| return context.fail("cannot read {s}: {s}", .{ source, @errorName(err) })) |entry| {
        const target = try std.Io.Dir.path.join(context.arena, &.{ destination, entry.path });
        switch (entry.kind) {
            .directory => std.Io.Dir.cwd().createDirPath(context.io, target) catch |err|
                return context.fail("cannot create {s}: {s}", .{ target, @errorName(err) }),
            .file => {
                const bytes = entry.dir.readFileAlloc(context.io, entry.basename, context.arena, .limited(max_completion_size)) catch |err|
                    return context.fail("cannot read {s}/{s}: {s}", .{ source, entry.path, @errorName(err) });
                try writeChanged(context, destination, entry.path, bytes);
            },
            else => {},
        }
    }
    try deleteStale(context, source_dir, destination);
}

/// Deletes each file under `destination` that `source` does not hold.
fn deleteStale(context: Context, source: std.Io.Dir, destination: []const u8) Error!void {
    var dir = std.Io.Dir.cwd().openDir(context.io, destination, .{ .iterate = true }) catch |err|
        return context.fail("cannot read {s}: {s}", .{ destination, @errorName(err) });
    defer dir.close(context.io);
    var walker = try dir.walk(context.arena);
    defer walker.deinit();
    var stale: std.ArrayList([]const u8) = .empty;
    while (walker.next(context.io) catch |err| return context.fail("cannot read {s}: {s}", .{ destination, @errorName(err) })) |entry| {
        if (entry.kind != .file) continue;
        source.access(context.io, entry.path, .{}) catch try stale.append(context.arena, try context.arena.dupe(u8, entry.path));
    }
    for (stale.items) |path| dir.deleteFile(context.io, path) catch |err|
        return context.fail("cannot delete {s}/{s}: {s}", .{ destination, path, @errorName(err) });
}

/// `$XDG_CACHE_HOME/kosm/projects/<hash>/` (else under `~/.cache`), the hash of the project's
/// `root`.
fn runnerFolder(context: Context, environ: *const std.process.Environ.Map, root: []const u8) Error![]const u8 {
    const cache_home = if (environ.get("XDG_CACHE_HOME")) |given| (if (std.Io.Dir.path.isAbsolute(given)) given else null) else null;
    const base = cache_home orelse blk: {
        const home = environ.get("HOME") orelse return context.fail("neither XDG_CACHE_HOME nor HOME is set, so a project has no folder to build in", .{});
        break :blk try std.Io.Dir.path.join(context.arena, &.{ home, ".cache" });
    };
    const name = try context.arena.print("{x:0>16}", .{std.hash.Wyhash.hash(0, root)});
    return std.Io.Dir.path.join(context.arena, &.{ base, "kosm", "projects", name });
}

fn expandHome(context: Context, environ: *const std.process.Environ.Map, target: []const u8) Error![]const u8 {
    if (!std.mem.startsWith(u8, target, "~")) return target;
    if (target.len > 1 and target[1] != '/') return context.fail("{s}: only ~/ is expanded, to the home directory", .{target});
    const home = environ.get("HOME") orelse return context.fail("HOME is not set, so {s} cannot be expanded", .{target});
    return std.Io.Dir.path.join(context.arena, &.{ home, std.mem.trimStart(u8, target[1..], "/") });
}

fn readPins(context: Context, project: Project) Error![:0]const u8 {
    return std.Io.Dir.cwd().readFileAllocOptions(context.io, project.pins, context.arena, .limited(max_pins_size), .of(u8), 0) catch |err|
        context.fail("cannot read {s}: {s}", .{ project.pins, @errorName(err) });
}

fn invalidPins(context: Context, project: Project) Error {
    return context.fail("{s} is no struct of .dependencies, as in a build.zig.zon: .{{ .dependencies = .{{ .kosm = .{{ .url = ..., .hash = ... }}, ... }} }}", .{project.pins});
}

/// The pins with what a config's manifest has besides: a name, its fingerprint (fixed per
/// project, so the manifest stays the same), Zig's version and the paths.
fn runnerManifest(context: Context, project: Project, pins: [:0]const u8) Error![:0]const u8 {
    var id: u32 = @truncate(std.hash.Wyhash.hash(1, project.root));
    if (id == 0 or id == std.math.maxInt(u32)) id = 1;
    const fingerprint = @as(u64, std.hash.Crc32.hash(manifest_name)) << 32 | id;
    var source = pins;
    const fields = [_]struct { []const u8, []const u8 }{
        .{ "name", "." ++ manifest_name },
        .{ "version", "\"0.0.0\"" },
        .{ "fingerprint", try context.arena.print("0x{x}", .{fingerprint}) },
        .{ "minimum_zig_version", try context.arena.print("\"{f}\"", .{std.zig.fmtString(kosm_package.minimum_zig_version)}) },
        .{ "paths", ".{\"\"}" },
    };
    for (fields) |field| {
        const edited = manifest.withField(context.arena, source, field[0], field[1]) catch return invalidPins(context, project);
        source = try context.arena.dupeSentinel(u8, edited, 0);
    }
    return source;
}

/// A `packages.zon` following each pin: its url without the commit, and the ref in a
/// `?ref=` of the url, so `kosm update` fetches the same branch again.
fn followed(context: Context, project: Project, pins: [:0]const u8) Error![]const u8 {
    var packages: Packages = .{};
    for (manifest.dependencies(context.arena, pins) catch return invalidPins(context, project)) |dependency| {
        const url = dependency.url orelse continue;
        const without_commit = url[0 .. std.mem.findScalar(u8, url, '#') orelse url.len];
        const query = std.mem.find(u8, without_commit, "?ref=");
        try packages.put(context.arena, .{
            .name = dependency.name,
            .url = without_commit[0 .. query orelse without_commit.len],
            .ref = if (query) |start| without_commit[start + "?ref=".len ..] else null,
        });
    }
    var text: std.Io.Writer.Allocating = .init(context.arena);
    try packages.write(&text.writer);
    return text.written();
}

/// Links `kosmoi/project.<extension>` to the project's kosmos, replacing a link to another.
fn linkKosmos(context: Context, project: Project) Error!void {
    const base_name = std.Io.Dir.path.basename(project.script);
    const extension = base_name[std.mem.findScalar(u8, base_name, '.') orelse base_name.len ..];
    const kosmoi = try std.Io.Dir.path.join(context.arena, &.{ project.runner, "kosmoi" });
    var dir = std.Io.Dir.cwd().openDir(context.io, kosmoi, .{ .iterate = true }) catch |err|
        return context.fail("cannot open {s}: {s}", .{ kosmoi, @errorName(err) });
    defer dir.close(context.io);
    const link_name = try context.arena.print("{s}{s}", .{ kosmos_name, extension });
    var iterator = dir.iterate();
    while (iterator.next(context.io) catch |err| return context.fail("cannot read {s}: {s}", .{ kosmoi, @errorName(err) })) |entry| {
        if (std.mem.eql(u8, entry.name, link_name)) {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (dir.readLink(context.io, entry.name, &buffer)) |length| {
                if (std.mem.eql(u8, buffer[0..length], project.script)) continue;
            } else |_| {}
        }
        dir.deleteFile(context.io, entry.name) catch |err| return context.fail("cannot replace {s}/{s}: {s}", .{ kosmoi, entry.name, @errorName(err) });
    }
    dir.symLink(context.io, project.script, link_name, .{}) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return context.fail("cannot link {s}/{s} to {s}: {s}", .{ kosmoi, link_name, project.script, @errorName(err) }),
    };
}

fn writeChanged(context: Context, folder: []const u8, name: []const u8, bytes: []const u8) Error!void {
    const path = try std.Io.Dir.path.join(context.arena, &.{ folder, name });
    if (std.Io.Dir.cwd().readFileAlloc(context.io, path, context.arena, .limited(max_completion_size))) |existing| {
        if (std.mem.eql(u8, existing, bytes)) return;
    } else |_| {}
    std.Io.Dir.cwd().writeFile(context.io, .{ .sub_path = path, .data = bytes }) catch |err|
        return context.fail("cannot write {s}: {s}", .{ path, @errorName(err) });
}

const testing = std.testing;

test "a target starting ./, ../, / or ~, or exactly ., is a project; any other a kosmos" {
    for ([_][]const u8{ ".", "./", "./docs/kosm.lua", "../site", "/srv/site", "~", "~/site" }) |target| try testing.expect(isPath(target));
    for ([_][]const u8{ "personal", "personal.nord", "kosm_base", ".hidden", "..", "frost/" }) |target| try testing.expect(!isPath(target));
}

/// A context for `find` in `tmp`, whose `site/kosm/` holds `root.lua`, `kosm.zon` and
/// `dark.lua`, failing into `stderr`.
fn testContext(arena: std.mem.Allocator, tmp: std.testing.TmpDir, stderr: *std.Io.Writer.Allocating) !Context {
    try tmp.dir.createDirPath(testing.io, "site/kosm");
    try tmp.dir.createDirPath(testing.io, "site/docs");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site/kosm/root.lua", .data = "return {}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site/kosm/kosm.zon", .data = ".{ .dependencies = .{} }\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site/kosm/dark.lua", .data = "return {}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site/docs/theme.lua", .data = "return {}\n" });
    return .{ .io = testing.io, .arena = arena, .config = "", .stdout = &stderr.writer, .stderr = &stderr.writer };
}

test "a project's root or kosm/ folder gives kosm/root.lua, a file in kosm/ itself, each with kosm/kosm.zon, built in the cache" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stderr: std.Io.Writer.Allocating = .init(arena);
    const context = try testContext(arena, tmp, &stderr);
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", root);

    const site = try std.Io.Dir.path.join(arena, &.{ root, "site" });
    const kosm_folder = try std.Io.Dir.path.join(arena, &.{ site, "kosm" });
    const by_root = try find(context, &environ, site);
    try testing.expectEqualStrings(site, by_root.root);
    try testing.expectEqualStrings(kosm_folder, by_root.folder);
    try testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ kosm_folder, "root.lua" }), by_root.script);
    try testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ kosm_folder, "kosm.zon" }), by_root.pins);
    try testing.expect(std.mem.startsWith(u8, by_root.runner, try std.Io.Dir.path.join(arena, &.{ root, ".cache/kosm/projects/" })));
    // The same project by another spelling builds in the same folder, its root being the same.
    const by_folder = try find(context, &environ, "~/site/kosm");
    try testing.expectEqualStrings(by_root.script, by_folder.script);
    try testing.expectEqualStrings(site, by_folder.root);
    try testing.expectEqualStrings(by_root.runner, by_folder.runner);
    const dark = try find(context, &environ, try std.Io.Dir.path.join(arena, &.{ kosm_folder, "dark.lua" }));
    try testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ kosm_folder, "dark.lua" }), dark.script);
    try testing.expectEqualStrings(by_root.runner, dark.runner);

    try testing.expectError(error.Failed, find(context, &environ, try std.Io.Dir.path.join(arena, &.{ site, "docs/theme.lua" })));
    try testing.expect(std.mem.endsWith(u8, stderr.written(), "/site/docs/theme.lua is outside a kosm/ folder; a project keeps its kosmoi in kosm/ at its root, beside kosm/kosm.zon\n"));
    stderr.clearRetainingCapacity();
    try testing.expectError(error.Failed, find(context, &environ, try std.Io.Dir.path.join(arena, &.{ site, "docs" })));
    try testing.expect(std.mem.endsWith(u8, stderr.written(), "/site/docs holds no kosm/ folder, where a project keeps its kosmos (kosm/root.lua) and its pins (kosm/kosm.zon)\n"));
    stderr.clearRetainingCapacity();
    try testing.expectError(error.Failed, find(context, &environ, "~/nowhere"));
    try testing.expectEqualStrings("error: cannot open the project ~/nowhere: FileNotFound\n", stderr.written());
    try environ.put("XDG_CACHE_HOME", "/var/cache/user");
    try testing.expect(std.mem.startsWith(u8, (try find(context, &environ, site)).runner, "/var/cache/user/kosm/projects/"));
}

test "a kosm/ folder without its kosmos or its pins, and the old layout, are refused naming the layout" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stderr: std.Io.Writer.Allocating = .init(arena);
    const context = try testContext(arena, tmp, &stderr);
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", root);

    try tmp.dir.deleteFile(testing.io, "site/kosm/root.lua");
    try testing.expectError(error.Failed, find(context, &environ, "~/site"));
    try testing.expect(std.mem.endsWith(u8, stderr.written(), "/site/kosm holds no root.lua, the kosmos of a project; give the kosmos' file to apply another one\n"));
    stderr.clearRetainingCapacity();
    try tmp.dir.deleteFile(testing.io, "site/kosm/kosm.zon");
    try testing.expectError(error.Failed, find(context, &environ, "~/site/kosm/dark.lua"));
    try testing.expect(std.mem.endsWith(u8, stderr.written(), "/site/kosm holds no kosm.zon, pinning the packages the project uses (kosm, kosm_lua and its apps and looks)\n"));
    stderr.clearRetainingCapacity();

    try tmp.dir.createDirPath(testing.io, "old");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old/kosm.lua", .data = "return {}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old/kosm.zon", .data = ".{ .dependencies = .{} }\n" });
    try testing.expectError(error.Failed, find(context, &environ, "~/old"));
    try testing.expect(std.mem.endsWith(u8, stderr.written(), "/old holds kosm.lua, the old place of a project's kosmos; move it to kosm/root.lua, and kosm.zon beside it to kosm/kosm.zon\n"));
}

test "kosm add, remove and update find a project from its root and from its kosm/ folder, and refuse the old layout" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stderr: std.Io.Writer.Allocating = .init(arena);
    const context = try testContext(arena, tmp, &stderr);
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", root);
    const site = try std.Io.Dir.path.join(arena, &.{ root, "site" });
    try tmp.dir.createDirPath(testing.io, "old");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old/kosm.zon", .data = ".{ .dependencies = .{} }\n" });
    try tmp.dir.createDirPath(testing.io, "config/kosm");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config/kosm/kosm.zon", .data = ".{ .optimize = .Debug }\n" });

    for ([_][]const u8{ "site", "site/kosm" }) |folder| {
        const found = (try inFolder(context, &environ, try std.Io.Dir.path.join(arena, &.{ root, folder }))).?;
        try testing.expectEqualStrings(site, found.root);
        try testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ site, "kosm/kosm.zon" }), found.pins);
    }
    // A config's settings are no pins, and a folder deeper in the project is no project.
    for ([_][]const u8{ "site/docs", "config/kosm" }) |folder| {
        try testing.expectEqual(null, try inFolder(context, &environ, try std.Io.Dir.path.join(arena, &.{ root, folder })));
    }
    try testing.expectError(error.Failed, inFolder(context, &environ, try std.Io.Dir.path.join(arena, &.{ root, "old" })));
    try testing.expect(std.mem.endsWith(u8, stderr.written(), "/old holds kosm.zon, the old place of a project's pins; move it to kosm/kosm.zon, and kosm.lua beside it to kosm/root.lua\n"));
}

test "a project's kosm/ gets a copy of its runner's completion files, and its editor files and .gitignore where missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stderr: std.Io.Writer.Allocating = .init(arena);
    var context = try testContext(arena, tmp, &stderr);
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", root);
    const found = try find(context, &environ, "~/site");
    context.config = try std.Io.Dir.path.join(arena, &.{ root, "runner" });
    try tmp.dir.createDirPath(testing.io, "runner/zig-out/completions/lua");
    try tmp.dir.createDirPath(testing.io, "runner/zig-out/editor");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "runner/zig-out/completions/lua/kosm.lua", .data = "---@class kosm\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "runner/zig-out/completions/lua/types.lua", .data = "---@class Color\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "runner/zig-out/editor/.luarc.json", .data = "{}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site/kosm/.gitignore", .data = "mine\n" });

    try createEditorFiles(context, found);
    try testing.expectEqualStrings("created kosm/.luarc.json\n", stderr.written());
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("---@class kosm\n", try tmp.dir.readFile(testing.io, "site/kosm/zig-out/completions/lua/kosm.lua", &buffer));
    try testing.expectEqualStrings("{}\n", try tmp.dir.readFile(testing.io, "site/kosm/.luarc.json", &buffer));
    try testing.expectEqualStrings("mine\n", try tmp.dir.readFile(testing.io, "site/kosm/.gitignore", &buffer));

    // A file the build no longer writes goes; one the user edited stays.
    stderr.clearRetainingCapacity();
    try tmp.dir.deleteFile(testing.io, "runner/zig-out/completions/lua/types.lua");
    try tmp.dir.deleteFile(testing.io, "site/kosm/.gitignore");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site/kosm/.luarc.json", .data = "{ \"mine\": 1 }\n" });
    try createEditorFiles(context, found);
    try testing.expectEqualStrings("created kosm/.gitignore\n", stderr.written());
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "site/kosm/zig-out/completions/lua/types.lua", .{}));
    try testing.expectEqualStrings("{ \"mine\": 1 }\n", try tmp.dir.readFile(testing.io, "site/kosm/.luarc.json", &buffer));
    try testing.expectEqualStrings(ignore_file, try tmp.dir.readFile(testing.io, "site/kosm/.gitignore", &buffer));
}

test "the runner folder holds the pins as a manifest, follows their refs, links the kosmos, and keeps unchanged files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stderr: std.Io.Writer.Allocating = .init(arena);
    const context = try testContext(arena, tmp, &stderr);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site/kosm/kosm.zon", .data =
        \\.{
        \\    // What the site wears.
        \\    .dependencies = .{
        \\        .kosm = .{ .url = "git+https://example.com/kosm?ref=master#0123", .hash = "kosm-0.0.0-AAAA" },
        \\        .kosm_frost = .{ .url = "git+https://example.com/kosm_frost#4567", .hash = "kosm_frost-0.0.0-BBBB" },
        \\    },
        \\}
        \\
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", root);
    const project = try find(context, &environ, try std.Io.Dir.path.join(arena, &.{ root, "site" }));
    try prepare(context, project);

    const read = struct {
        fn read(allocator: std.mem.Allocator, folder: []const u8, name: []const u8) ![:0]const u8 {
            return std.Io.Dir.cwd().readFileAllocOptions(testing.io, try std.Io.Dir.path.join(allocator, &.{ folder, name }), allocator, .limited(1 << 20), .of(u8), 0);
        }
    }.read;
    const runner_manifest = try read(arena, project.runner, "build.zig.zon");
    try testing.expectEqualStrings("kosm_project", (try manifest.packageName(arena, runner_manifest)).?);
    try testing.expectEqual(2, (try manifest.dependencies(arena, runner_manifest)).len);
    try testing.expect(std.mem.find(u8, runner_manifest, "// What the site wears.") != null);
    try testing.expectEqualStrings(init_command.build_file, try read(arena, project.runner, "build.zig"));
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const packages = try Packages.parse(arena, try read(arena, project.runner, "packages.zon"), &diagnostics);
    try testing.expectEqualStrings("git+https://example.com/kosm", packages.find("kosm").?.url);
    try testing.expectEqualStrings("master", packages.find("kosm").?.ref.?);
    try testing.expectEqual(null, packages.find("kosm_frost").?.ref);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const link = try std.Io.Dir.path.join(arena, &.{ project.runner, "kosmoi/project.lua" });
    try testing.expectEqualStrings(project.script, buffer[0..try std.Io.Dir.cwd().readLink(testing.io, link, &buffer)]);

    // Preparing again changes no byte, so nothing rebuilds; a kosmos given by another file is
    // linked in place of the first.
    const before = try std.Io.Dir.cwd().statFile(testing.io, try std.Io.Dir.path.join(arena, &.{ project.runner, "build.zig.zon" }), .{});
    try prepare(context, project);
    const after = try std.Io.Dir.cwd().statFile(testing.io, try std.Io.Dir.path.join(arena, &.{ project.runner, "build.zig.zon" }), .{});
    try testing.expectEqual(before.mtime, after.mtime);
    try testing.expectEqualStrings(runner_manifest, try read(arena, project.runner, "build.zig.zon"));
    var other = project;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site/kosm/other.kosmos", .data = "" });
    other.script = try std.Io.Dir.path.join(arena, &.{ project.folder, "other.kosmos" });
    try prepare(context, other);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, link, .{}));
    const other_link = try std.Io.Dir.path.join(arena, &.{ project.runner, "kosmoi/project.kosmos" });
    try testing.expectEqualStrings(other.script, buffer[0..try std.Io.Dir.cwd().readLink(testing.io, other_link, &buffer)]);

    // What `kosm add` leaves in the runner's manifest goes back into kosm.zon, keeping its comment.
    const added = try manifest.withoutDependency(arena, runner_manifest, "kosm_frost");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.Io.Dir.path.join(arena, &.{ project.runner, "build.zig.zon" }), .data = added.? });
    try savePins(context, project);
    const pins = try read(arena, project.folder, "kosm.zon");
    try testing.expect(std.mem.find(u8, pins, "// What the site wears.") != null);
    try testing.expect(!try manifest.hasDependency(arena, pins, "kosm_frost"));
    try testing.expect(try manifest.hasDependency(arena, pins, "kosm"));
    try testing.expectEqual(null, try manifest.packageName(arena, pins));
}

test "a kosm.zon with a .path pin, or none of .dependencies, is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stderr: std.Io.Writer.Allocating = .init(arena);
    const context = try testContext(arena, tmp, &stderr);
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", root);
    const project = try find(context, &environ, try std.Io.Dir.path.join(arena, &.{ root, "site" }));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site/kosm/kosm.zon", .data = ".{ .dependencies = .{ .kosm_frost = .{ .path = \"../frost\" } } }\n" });
    try testing.expectError(error.Failed, prepare(context, project));
    try testing.expect(std.mem.endsWith(u8, stderr.written(), "kosm.zon: 'kosm_frost' is a .path dependency, which a project's runner folder cannot reach; pin a url (zig fetch of the folder gives one)\n"));
    stderr.clearRetainingCapacity();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site/kosm/kosm.zon", .data = "12\n" });
    try testing.expectError(error.Failed, prepare(context, project));
    try testing.expect(std.mem.find(u8, stderr.written(), "is no struct of .dependencies") != null);
}
