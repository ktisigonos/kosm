//! Walks a kosmos tree: plans every app in it, each `apply` writing into one shared plan
//! under its path in the tree ("terminal.kitty"), and later reloads them. Null optional
//! apps are skipped, and so is an app whose files match no file, with a warning.

const std = @import("std");
const kosm = @import("kosm");
const discovery = @import("discovery.zig");
const report = @import("report.zig");

/// Everything an app's `Output` shares with the others.
pub const Context = struct {
    /// Scratch memory for every apply; freed by the caller afterwards.
    allocator: std.mem.Allocator,
    /// Absolute home directory that `~` expands to.
    home: []const u8,
    /// The folders an app's file paths may start from (relative ones from the applied kosmos'
    /// folder); null refuses relative paths and the `~~` forms.
    places: ?kosm.Places = null,
    adapters: []const kosm.Adapter,
    /// Adapter names packages clash on; using one fails.
    adapter_clashes: []const kosm.Output.AdapterClash = &.{},
    plan: *kosm.Plan,
    diagnostics: *kosm.Diagnostics,
    /// What the apps report without failing.
    warnings: *kosm.Warnings,
};

/// The first app failed; `context.diagnostics` names it.
pub const Error = error{ApplyFailed};

/// Calls `apply` on every app in `tree`, in field order, stopping at the first failure.
pub fn planTree(tree: anytype, context: Context) Error!void {
    try planNode(tree, "", context);
}

fn planNode(node: anytype, comptime path: []const u8, context: Context) Error!void {
    @setEvalBranchQuota(discovery.branch_quota);
    const Node = @TypeOf(node);
    if (@typeInfo(Node) == .optional) {
        if (node) |present| try planNode(present, path, context);
        return;
    }
    if (comptime discovery.isApp(Node)) {
        _ = try planApp(node, path, context);
        return;
    }
    if (comptime !discovery.containsApp(Node)) return;
    inline for (@typeInfo(Node).@"struct".field_names) |name| {
        const child_path = if (path.len == 0) name else path ++ "." ++ name;
        try planNode(@field(node, name), child_path, context);
    }
}

/// Whether `planApp` planned the app or skipped it.
pub const Planned = enum {
    planned,
    /// Its files match no file, so its program is not installed or has not run yet. Nothing
    /// it planned is kept, and the last warning says why.
    skipped,
};

/// Calls `apply` on one app, as `planTree` does for each, under its `path` in the tree. An app
/// failing because its files match no file is skipped: everything it planned and warned is
/// dropped, and one warning says so.
pub fn planApp(app: anytype, comptime path: []const u8, context: Context) Error!Planned {
    const before = context.plan.mark();
    const warnings_before = context.warnings.items.items.len;
    var output: kosm.Output = .{
        .allocator = context.allocator,
        .home = context.home,
        .places = context.places,
        .adapters = context.adapters,
        .adapter_clashes = context.adapter_clashes,
        .plan = context.plan,
        .diagnostics = context.diagnostics,
        .warnings = context.warnings,
        .app = path,
        .kosmos = context.diagnostics.kosmos,
    };
    app.apply(&output) catch |err| {
        if (context.diagnostics.matched_no_file) return skip(path, context, before, warnings_before);
        // Output's own errors already explain themselves; an app's own error only has its name.
        if (context.diagnostics.message().len == 0) context.diagnostics.set(path, "", "apply failed: {s}", .{@errorName(err)});
        return error.ApplyFailed;
    };
    // A modifier cannot fail, so a script's failure in one the app applied is only recorded.
    if (kosm.failure.message()) |message| {
        context.diagnostics.set(path, "", "{s}", .{message});
        return error.ApplyFailed;
    }
    return .planned;
}

/// Turns the app's failure on a file matching no file into a warning, and drops what it planned.
fn skip(path: []const u8, context: Context, before: kosm.Plan.Mark, warnings_before: usize) Error!Planned {
    const diagnostics = context.diagnostics;
    context.plan.dropSince(before, path) catch return failOutOfMemory(path, diagnostics);
    context.warnings.items.shrinkRetainingCapacity(warnings_before);
    const file = context.warnings.allocator.dupe(u8, diagnostics.file) catch return failOutOfMemory(path, diagnostics);
    context.warnings.add(path, file, "{s}, so the app is skipped (is its program installed, and has it run once?)", .{diagnostics.message()}) catch
        return failOutOfMemory(path, diagnostics);
    diagnostics.set("", "", "", .{});
    // A script's failure recorded before the skip belongs to the app that was dropped.
    kosm.failure.clear();
    return .skipped;
}

fn failOutOfMemory(path: []const u8, diagnostics: *kosm.Diagnostics) Error {
    diagnostics.set(path, "", "out of memory", .{});
    return error.ApplyFailed;
}

/// Which apps an apply reloads.
pub const Reloads = union(enum) {
    /// Every app, as `--reload` asks.
    all,
    /// The apps that changed a file or link of this plan, and those planning none, whose
    /// program keeps everything kosm sets outside files.
    changed: *const kosm.Plan,

    fn wants(reloads: Reloads, app: []const u8) bool {
        const plan = switch (reloads) {
            .all => return true,
            .changed => |plan| plan,
        };
        var plans_any = false;
        for (plan.files.items) |file| {
            for (file.edits.items) |edit| {
                if (!std.mem.eql(u8, edit.owner, app)) continue;
                if (file.changed()) return true;
                plans_any = true;
            }
        }
        for (plan.links.items) |link| {
            if (!std.mem.eql(u8, link.owner, app)) continue;
            if (link.changed()) return true;
            plans_any = true;
        }
        return !plans_any;
    }
};

/// Calls `reload` on every app in `tree` that has one and that `reloads` picks, in field order.
/// A failure is a warning on `warnings` naming `kosmos` and the app, and the rest still reload.
/// `home` is what `~/` in a reload command's arguments expands to.
pub fn reloadTree(tree: anytype, reloads: Reloads, io: std.Io, home: []const u8, kosmos: []const u8, warnings: *std.Io.Writer) std.Io.Writer.Error!void {
    try reloadNode(tree, "", .{ .reloads = reloads, .io = io, .home = home, .kosmos = kosmos, .warnings = warnings });
}

const ReloadContext = struct {
    reloads: Reloads,
    io: std.Io,
    home: []const u8,
    kosmos: []const u8,
    warnings: *std.Io.Writer,
};

fn reloadNode(node: anytype, comptime path: []const u8, context: ReloadContext) std.Io.Writer.Error!void {
    @setEvalBranchQuota(discovery.branch_quota);
    const Node = @TypeOf(node);
    if (@typeInfo(Node) == .optional) {
        if (node) |present| try reloadNode(present, path, context);
        return;
    }
    if (comptime discovery.isApp(Node)) {
        if (comptime !discovery.hasReload(Node)) return;
        if (!context.reloads.wants(path)) return;
        var reloader: kosm.Reloader = .{ .io = context.io, .home = context.home };
        node.reload(&reloader) catch |err| {
            const reason = if (reloader.failure().len != 0) reloader.failure() else @errorName(err);
            try report.reloadFailed(context.warnings, context.kosmos, path, reason);
        };
        return;
    }
    if (comptime !discovery.containsApp(Node)) return;
    inline for (@typeInfo(Node).@"struct".field_names) |name| {
        const child_path = if (path.len == 0) name else path ++ "." ++ name;
        try reloadNode(@field(node, name), child_path, context);
    }
}

const testing = std.testing;

const lines_adapter: kosm.Adapter = .{ .name = "lines", .extensions = &.{".lines"}, .serialize = serializeLines };

fn serializeLines(writer: *std.Io.Writer, root: kosm.Value, context: *kosm.Adapter.Context) kosm.Adapter.Error!void {
    _ = context;
    for (root.table) |entry| try writer.print("{s} = {d}\n", .{ entry.key, entry.value.integer });
}

const WritingApp = struct {
    file: []const u8,
    size: u8 = 1,
    pub fn apply(self: WritingApp, output: *kosm.Output) !void {
        try output.generate(.{ .file = self.file }, .{ .size = self.size });
    }
};

const FailingApp = struct {
    pub fn apply(self: FailingApp, output: *kosm.Output) !void {
        _ = self;
        _ = output;
        return error.GlowMissing;
    }
};

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    plan: kosm.Plan,
    diagnostics: kosm.Diagnostics = .{},
    warnings: kosm.Warnings,

    fn init(fixture: *Fixture) void {
        fixture.* = .{ .arena = .init(testing.allocator), .plan = .init(testing.allocator, testing.io), .warnings = undefined };
        fixture.warnings = .init(fixture.arena.allocator());
    }

    fn deinit(fixture: *Fixture) void {
        fixture.plan.deinit();
        fixture.arena.deinit();
    }

    fn context(fixture: *Fixture, home: []const u8) Context {
        return .{
            .allocator = fixture.arena.allocator(),
            .home = home,
            .adapters = &.{lines_adapter},
            .plan = &fixture.plan,
            .diagnostics = &fixture.diagnostics,
            .warnings = &fixture.warnings,
        };
    }
};

test "every app in nested structs is planned under its tree path, null ones are skipped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(testing.io, &home_buffer)];
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const tree = .{
        .terminal = .{ .kitty = WritingApp{ .file = "~/a.lines" }, .foot = @as(?WritingApp, null) },
        .editor = @as(?WritingApp, .{ .file = "~/b.lines", .size = 2 }),
        .modifier = kosm.Modifier{},
    };
    try planTree(tree, fixture.context(home));
    try testing.expectEqual(2, fixture.plan.files.items.len);
    try testing.expectEqualStrings("terminal.kitty", fixture.plan.files.items[0].owner());
    try testing.expectEqualStrings("editor", fixture.plan.files.items[1].owner());
    try testing.expectEqualStrings("size = 2\n", fixture.plan.files.items[1].new);
}

test "an app's own error is reported with its path" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try testing.expectError(error.ApplyFailed, planTree(.{ .bar = .{ .waybar = FailingApp{} } }, fixture.context("/home/test")));
    try testing.expectEqualStrings("bar.waybar", fixture.diagnostics.app);
    try testing.expectEqualStrings("apply failed: GlowMissing", fixture.diagnostics.message());
}

const RecordingApp = struct {
    pub fn apply(self: RecordingApp, output: *kosm.Output) !void {
        _ = self;
        _ = output;
        kosm.failure.record("colors/sepia.lua:6: attempt to index a nil value", .{});
    }
};

test "a failure a modifier recorded while an app applied fails that app with the script's message" {
    defer kosm.failure.clear();
    kosm.failure.clear();
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try testing.expectError(error.ApplyFailed, planTree(.{ .terminal = .{ .kitty = RecordingApp{} } }, fixture.context("/home/test")));
    try testing.expectEqualStrings("terminal.kitty", fixture.diagnostics.app);
    try testing.expectEqualStrings("colors/sepia.lua:6: attempt to index a nil value", fixture.diagnostics.message());
}

const ReloadingApp = struct {
    command: []const []const u8,
    reloads: *usize,

    pub fn apply(self: ReloadingApp, output: *kosm.Output) !void {
        _ = self;
        _ = output;
    }

    pub fn reload(self: ReloadingApp, reloader: *kosm.Reloader) !void {
        self.reloads.* += 1;
        try reloader.run(self.command);
    }
};

test "every app with reload reloads, and a failing one is a warning while the rest go on" {
    var reloads: usize = 0;
    const tree = .{
        .terminal = .{
            .kitty = ReloadingApp{ .command = &.{"false"}, .reloads = &reloads },
            .foot = @as(?ReloadingApp, null),
        },
        .bar = ReloadingApp{ .command = &.{"true"}, .reloads = &reloads },
        .editor = WritingApp{ .file = "~/a.lines" },
    };
    var buffer: [256]u8 = undefined;
    var warnings: std.Io.Writer = .fixed(&buffer);
    try reloadTree(tree, .all, testing.io, "/home/test", "frost", &warnings);
    try testing.expectEqual(2, reloads);
    try testing.expectEqualStrings("warning: kosmos 'frost', app 'terminal.kitty': reload failed: 'false' exited with code 1\n", warnings.buffered());
}

test "an app planning no file reloads on every apply, since its program keeps everything outside files" {
    var reloads: usize = 0;
    var plan: kosm.Plan = .init(testing.allocator, testing.io);
    defer plan.deinit();
    var buffer: [256]u8 = undefined;
    var warnings: std.Io.Writer = .fixed(&buffer);
    try reloadTree(.{ .wallpaper = ReloadingApp{ .command = &.{"true"}, .reloads = &reloads } }, .{ .changed = &plan }, testing.io, "/home/test", "frost", &warnings);
    try testing.expectEqual(1, reloads);
}

const MissingFileApp = struct {
    pub fn apply(self: MissingFileApp, output: *kosm.Output) !void {
        _ = self;
        try output.generate(.{ .file = "~/written.lines" }, .{ .size = 1 });
        try output.warn("", "font missing", .{});
        _ = try output.find(.{ .files = "~/.config/blender/*/config/*" });
    }
};

test "an app whose files match no file is skipped with a warning, and nothing it planned is kept" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(testing.io, &home_buffer)];
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const tree = .{ .blender = MissingFileApp{}, .kitty = WritingApp{ .file = "~/a.lines" } };
    try planTree(tree, fixture.context(home));
    try testing.expectEqual(1, fixture.plan.files.items.len);
    try testing.expectEqualStrings("kitty", fixture.plan.files.items[0].owner());
    try testing.expectEqual(1, fixture.warnings.items.items.len);
    const warning = fixture.warnings.items.items[0];
    try testing.expectEqualStrings("blender", warning.app);
    try testing.expectEqualStrings("~/.config/blender/*/config/*", warning.file);
    try testing.expectEqualStrings("matches no file, so the app is skipped (is its program installed, and has it run once?)", warning.message);
    try testing.expectEqualStrings("", fixture.diagnostics.message());
}

const CatchingApp = struct {
    pub fn apply(self: CatchingApp, output: *kosm.Output) !void {
        _ = self;
        _ = output.find(.{ .files = "~/missing/*" }) catch {};
        return output.fail("", "glow missing", .{});
    }
};

test "a later failure of an app that caught its missing file still fails the apply" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try testing.expectError(error.ApplyFailed, planTree(.{ .waybar = CatchingApp{} }, fixture.context("/home/test")));
    try testing.expectEqualStrings("glow missing", fixture.diagnostics.message());
}

test "an Output error keeps the message Output wrote" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try testing.expectError(error.ApplyFailed, planTree(.{ .kitty = WritingApp{ .file = "relative.lines" } }, fixture.context("/home/test")));
    try testing.expectEqualStrings("kitty", fixture.diagnostics.app);
    try testing.expectEqualStrings("file paths start with ~/ or /", fixture.diagnostics.message());
}
