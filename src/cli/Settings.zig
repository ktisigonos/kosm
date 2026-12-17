//! A config project's `kosm.zon`: kosm's own settings, created by `kosm init` and edited by hand.
//! The file is optional; a missing one, or a missing field, takes the default.

const Settings = @This();

const std = @import("std");

/// The kosmoi `kosm build` builds when its command line names none.
build: Selection = .all,
/// How the config's kosmoi, apps and runners are compiled. `.debug` (the default) compiles in
/// seconds; `.safe` takes minutes but applies a few times faster, still stopping with a message
/// on a bug; `.fast` drops those checks for a little more speed.
optimize: std.builtin.Optimize = .debug,
/// Whether the runners keep their debug info, so a crash in kosm or a package shows the source
/// lines it went through. Off by default: a runner is then less than half the size, and so is
/// what each rebuild adds to the cache. kosm's own error messages are the same either way.
debug_info: bool = false,

/// Which kosmoi a command works on. A name means a kosmos file or group and every variant in
/// it ("frost", "frost.cold"), or one variant ("frost.iced"), as `kosm list` matches them.
pub const Selection = union(enum) {
    /// Every kosmos in `kosmoi/`, with its variants. Kosmoi that local apps and adapters or
    /// installed packages declare are left out.
    all,
    /// Only the named kosmoi, wherever they are declared.
    only: []const []const u8,
    /// Every kosmos in `kosmoi/` but the named ones.
    except: []const []const u8,
};

/// The file name in the config's root.
pub const file_name = "kosm.zon";

/// What a new config's settings file holds: every setting commented out at its default, so a
/// config follows kosm's defaults until its owner uncomments one.
pub const new_file =
    \\.{
    \\    // The kosmoi `kosm build` builds when its command line names none: .all (every one in
    \\    // kosmoi/), .{ .only = .{"frost"} } or .{ .except = .{"frost"} }.
    \\    // .build = .all,
    \\
    \\    // How kosmoi are compiled: .debug compiles in seconds, .safe takes minutes but applies a few
    \\    // times faster, .fast also drops the safety checks, .small makes the smallest executables.
    \\    // .optimize = .debug,
    \\
    \\    // Whether the compiled kosmoi keep their debug info, so a crash shows the source lines it
    \\    // went through; they are then more than twice as large.
    \\    // .debug_info = false,
    \\}
    \\
;

/// A settings file is a few lines; anything bigger is not one.
const max_size = 1024 * 1024;

pub const LoadError = error{ ParseZon, OutOfMemory } || std.Io.Dir.ReadFileAllocError;

/// Reads `path` into `arena`; a missing file gives the defaults. On `error.ParseZon`,
/// `diagnostics` says what is wrong with the file.
pub fn load(arena: std.mem.Allocator, io: std.Io, path: []const u8, diagnostics: *std.zon.parse.Diagnostics) LoadError!Settings {
    const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(max_size), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => |other| return other,
    };
    return std.zon.parse.fromSlice(Settings, .{ .gpa = arena, .arena = arena, .source = source, .diagnostics = diagnostics });
}

const testing = std.testing;

fn testParse(arena: std.mem.Allocator, source: [:0]const u8) !Settings {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Settings, .{ .gpa = arena, .arena = arena, .source = source, .diagnostics = &diagnostics });
}

test "build is all, only or except, and all when left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(.all, (try testParse(arena.allocator(), ".{}")).build);
    try testing.expectEqual(.all, (try testParse(arena.allocator(), ".{ .build = .all }")).build);
    const only = (try testParse(arena.allocator(), ".{ .build = .{ .only = .{ \"personal\", \"everforest\" } } }")).build.only;
    try testing.expectEqual(2, only.len);
    try testing.expectEqualStrings("everforest", only[1]);
    try testing.expectEqualStrings("personal.everforest", (try testParse(arena.allocator(), ".{ .build = .{ .except = .{\"personal.everforest\"} } }")).build.except[0]);
    try testing.expectError(error.ParseZon, testParse(arena.allocator(), ".{ .build = .some }"));
    try testing.expectError(error.ParseZon, testParse(arena.allocator(), ".{ .bild = .all }"));
}

test "a new settings file sets nothing, and uncommenting its settings gives the defaults" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualDeep(Settings{}, try testParse(arena.allocator(), new_file));

    var source: [:0]const u8 = new_file;
    inline for (@typeInfo(Settings).@"struct".field_names) |name| {
        const commented = "// ." ++ name ++ " = ";
        try testing.expectEqual(1, std.mem.count(u8, source, commented));
        const uncommented = try std.mem.replaceOwned(u8, arena.allocator(), source, commented, "." ++ name ++ " = ");
        source = try arena.allocator().dupeSentinel(u8, uncommented, 0);
    }
    try testing.expectEqualDeep(Settings{}, try testParse(arena.allocator(), source));
}

test "debug info is off when left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(!(try testParse(arena.allocator(), ".{}")).debug_info);
    try testing.expect((try testParse(arena.allocator(), ".{ .debug_info = true }")).debug_info);
}

test "optimize is debug when left out, and only Zig's modes are accepted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(.debug, (try testParse(arena.allocator(), ".{}")).optimize);
    try testing.expectEqual(.safe, (try testParse(arena.allocator(), ".{ .optimize = .safe }")).optimize);
    try testing.expectError(error.ParseZon, testParse(arena.allocator(), ".{ .optimize = .ReleaseSafe }"));
}
