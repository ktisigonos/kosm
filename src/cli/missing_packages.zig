//! Offers the official packages a kosmos names but its config or project does not pin: on a
//! terminal, kosm asks whether to add each one and pins it as `kosm add` does; otherwise, or on
//! no, it fails naming the exact `kosm add` command, before anything is built.

const std = @import("std");
const Context = @import("Context.zig");
const manifest = @import("manifest.zig");
const import_scanner = @import("import_scanner.zig");
const package_commands = @import("package_commands.zig");

pub const Error = package_commands.Error;

/// The prefix of an official package's name; only names with it are offered.
const official_prefix = "kosm_";
/// A kosmos file is a few thousand lines; anything bigger is not one.
const max_source_size = 16 * 1024 * 1024;

/// The `kosm_*` packages `source` names, each once, in order: a Zig file's imports of them, or
/// in any other language each word `kosm_<name>` used as a namespace (`kosm_frost.look()`) or
/// as a place (`~~kosm_frost/`), so prose mentioning a package names none.
pub fn named(arena: std.mem.Allocator, source: [:0]const u8, is_zig: bool) std.mem.Allocator.Error![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    if (is_zig) {
        var imports: std.ArrayList([]const u8) = .empty;
        try import_scanner.appendImports(arena, source, &imports);
        for (imports.items) |name| if (isPackageName(name)) try appendNew(arena, &found, name);
        return found.items;
    }
    var index: usize = 0;
    while (std.mem.findPos(u8, source, index, official_prefix)) |start| {
        var end = start + official_prefix.len;
        while (end < source.len and isNameByte(source[end])) end += 1;
        index = end;
        if (start > 0 and isNameByte(source[start - 1])) continue;
        if (end == start + official_prefix.len or end == source.len) continue;
        if (source[end] != '.' and source[end] != '/') continue;
        try appendNew(arena, &found, source[start..end]);
    }
    return found.items;
}

/// The packages of `names` that manifest `manifest_source` does not list, in order.
pub fn unpinned(arena: std.mem.Allocator, manifest_source: [:0]const u8, names: []const []const u8) manifest.Error![]const []const u8 {
    const pinned = try manifest.dependencyNames(arena, manifest_source);
    var missing: std.ArrayList([]const u8) = .empty;
    names: for (names) |name| {
        for (pinned) |pin| if (std.mem.eql(u8, pin, name)) continue :names;
        try missing.append(arena, name);
    }
    return missing.items;
}

/// Every `kosm_*` package the files of the config's kosmos `kosmos` name, and the kosmos itself
/// when it is a package's (`kosm apply kosm_frost`) and no file of the config gives it.
pub fn namedByKosmos(context: Context, kosmos: []const u8) Error![]const []const u8 {
    const first = kosmos[0 .. std.mem.findScalar(u8, kosmos, '.') orelse kosmos.len];
    var found: std.ArrayList([]const u8) = .empty;
    const kosmoi = try std.Io.Dir.path.join(context.arena, &.{ context.config, "kosmoi" });
    var dir = std.Io.Dir.cwd().openDir(context.io, kosmoi, .{ .iterate = true }) catch return found.items;
    defer dir.close(context.io);
    var local = false;
    var iterator = dir.iterate();
    while (iterator.next(context.io) catch null) |entry| {
        const stem = entry.name[0 .. std.mem.findScalar(u8, entry.name, '.') orelse entry.name.len];
        if (!std.mem.eql(u8, stem, first)) continue;
        local = true;
        const path = try std.Io.Dir.path.join(context.arena, &.{ kosmoi, entry.name });
        if (entry.kind == .directory) {
            try appendNamedInFolder(context, &found, path);
        } else try appendNamedInFile(context, &found, path);
    }
    if (!local and isPackageName(first)) try appendNew(context.arena, &found, first);
    return found.items;
}

/// Every `kosm_*` package file `path` names.
pub fn namedByFile(context: Context, path: []const u8) Error![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    try appendNamedInFile(context, &found, path);
    return found.items;
}

/// Asks whether to add each of `missing`, which `origin` names, from `repositories` followed by
/// its name, reading the answers from `answers` and asking on `context.stderr`; on yes adds it
/// as `kosm add` does. With no `answers` (not on a terminal), or on any answer but yes, fails
/// naming the `kosm add` command.
pub fn offer(context: Context, missing: []const []const u8, origin: []const u8, answers: ?*std.Io.Reader, repositories: []const u8) Error!void {
    for (missing) |name| {
        const url = try std.mem.concat(context.arena, u8, &.{ repositories, name });
        const reader = answers orelse return refuse(context, origin, name, url);
        try context.stderr.print("{s} names {s}, which is not pinned; add {s} from {s}? [y/N] ", .{ origin, name, name, url });
        try context.stderr.flush();
        const line = reader.takeDelimiter('\n') catch null;
        const answer = std.mem.trim(u8, line orelse "", " \t\r");
        if (!std.ascii.eqlIgnoreCase(answer, "y") and !std.ascii.eqlIgnoreCase(answer, "yes")) return refuse(context, origin, name, url);
        try package_commands.add(context, url);
    }
}

fn refuse(context: Context, origin: []const u8, name: []const u8, url: []const u8) Error {
    return context.fail("{s} names {s}, which is not pinned; add it with: kosm add {s}", .{ origin, name, url });
}

fn appendNamedInFolder(context: Context, found: *std.ArrayList([]const u8), folder: []const u8) Error!void {
    var dir = std.Io.Dir.cwd().openDir(context.io, folder, .{ .iterate = true }) catch return;
    defer dir.close(context.io);
    var iterator = dir.iterate();
    while (iterator.next(context.io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (std.mem.endsWith(u8, entry.name, ".zon")) continue;
        try appendNamedInFile(context, found, try std.Io.Dir.path.join(context.arena, &.{ folder, entry.name }));
    }
}

fn appendNamedInFile(context: Context, found: *std.ArrayList([]const u8), path: []const u8) Error!void {
    const source = std.Io.Dir.cwd().readFileAllocOptions(context.io, path, context.arena, .limited(max_source_size), .of(u8), 0) catch return;
    for (try named(context.arena, source, std.mem.endsWith(u8, path, ".zig"))) |name| try appendNew(context.arena, found, name);
}

fn appendNew(arena: std.mem.Allocator, found: *std.ArrayList([]const u8), name: []const u8) std.mem.Allocator.Error!void {
    for (found.items) |existing| if (std.mem.eql(u8, existing, name)) return;
    try found.append(arena, name);
}

fn isPackageName(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, official_prefix) or name.len == official_prefix.len) return false;
    for (name) |byte| if (!isNameByte(byte)) return false;
    return true;
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

const testing = std.testing;

test "a script names packages it uses as namespaces or places, never in prose; Zig its imports" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script =
        \\-- kosm_base's defaults stay, and my_kosm_x.y is someone else's.
        \\local look = krystallos.look()
        \\local kitty = kosm_kitty.from(look.theme)
        \\local wallpaper = "~~kosm_frost/snow.jxl"
        \\return { site = kosm_starlight.fromLook(look), kitty = kitty, again = kosm_kitty.from(look.theme) }
    ;
    const found = try named(arena, script, false);
    try testing.expectEqual(3, found.len);
    try testing.expectEqualStrings("kosm_kitty", found[0]);
    try testing.expectEqualStrings("kosm_frost", found[1]);
    try testing.expectEqualStrings("kosm_starlight", found[2]);
    const zig = try named(arena, "const a = @import(\"kosm_kitty\");\nconst b = @import(\"kosm\");\nconst c = @import(\"std\");\n// kosm_zen.App\n", true);
    try testing.expectEqual(1, zig.len);
    try testing.expectEqualStrings("kosm_kitty", zig[0]);
}

test "only the packages a manifest does not list are missing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = ".{ .dependencies = .{ .kosm = .{ .path = \"k\" }, .kosm_kitty = .{ .path = \"c\" } } }";
    const missing = try unpinned(arena, source, &.{ "kosm_kitty", "kosm_frost" });
    try testing.expectEqual(1, missing.len);
    try testing.expectEqualStrings("kosm_frost", missing[0]);
}

test "without a terminal, or answering no, the apply fails naming the kosm add command" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output: std.Io.Writer.Allocating = .init(arena);
    const context: Context = .{ .io = testing.io, .arena = arena, .config = "/nowhere", .stdout = &output.writer, .stderr = &output.writer };
    const expected = "error: kosmoi/site.lua names kosm_frost, which is not pinned; add it with: kosm add git+https://example.com/kosm_frost\n";
    try testing.expectError(error.Failed, offer(context, &.{"kosm_frost"}, "kosmoi/site.lua", null, "git+https://example.com/"));
    try testing.expectEqualStrings(expected, output.written());
    output.clearRetainingCapacity();
    var answers: std.Io.Reader = .fixed("n\n");
    try testing.expectError(error.Failed, offer(context, &.{"kosm_frost"}, "kosmoi/site.lua", &answers, "git+https://example.com/"));
    try testing.expectEqualStrings("kosmoi/site.lua names kosm_frost, which is not pinned; add kosm_frost from git+https://example.com/kosm_frost? [y/N] " ++ expected, output.written());
    output.clearRetainingCapacity();
    try testing.expectError(error.Failed, offer(context, &.{"kosm_frost"}, "kosmoi/site.lua", &answers, "git+https://example.com/"));
    try testing.expect(std.mem.endsWith(u8, output.written(), expected));
}
