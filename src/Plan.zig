//! Every file an apply will write, with its old contents and the edits apps planned in it,
//! computed in memory before anything is written. Owns all of its memory.

const Plan = @This();

const std = @import("std");

allocator: std.mem.Allocator,
io: std.Io,
files: std.ArrayList(File) = .empty,
links: std.ArrayList(Link) = .empty,
/// Index into `files` by absolute path; plans of thousands of files stay fast.
file_index: std.StringHashMapUnmanaged(usize) = .empty,
/// Index into `links` by absolute path.
link_index: std.StringHashMapUnmanaged(usize) = .empty,

/// One planned file.
pub const File = @import("Plan/File.zig");
/// One planned change inside a file.
pub const Edit = @import("Plan/Edit.zig");
/// One planned symbolic link.
pub const Link = @import("Plan/Link.zig");

/// Larger files are refused rather than read whole.
pub const max_file_size = 64 * 1024 * 1024;

/// An empty plan reading current contents through `io`.
pub fn init(allocator: std.mem.Allocator, io: std.Io) Plan {
    return .{ .allocator = allocator, .io = io };
}

/// Frees every planned file.
pub fn deinit(plan: *Plan) void {
    for (plan.files.items) |*file| plan.freeFile(file);
    plan.files.deinit(plan.allocator);
    for (plan.links.items) |link| plan.freeLink(link);
    plan.links.deinit(plan.allocator);
    plan.file_index.deinit(plan.allocator);
    plan.link_index.deinit(plan.allocator);
    plan.* = undefined;
}

fn freeFile(plan: *Plan, file: *File) void {
    plan.allocator.free(file.path);
    plan.allocator.free(file.display_path);
    if (file.old) |old| plan.allocator.free(old);
    for (file.edits.items) |edit| plan.freeEdit(edit);
    file.edits.deinit(plan.allocator);
    plan.allocator.free(file.new);
    if (file.group) |group| plan.allocator.free(group);
}

/// How far a plan has got, so that what one app plans after it can be dropped again.
pub const Mark = struct {
    files: usize,
    links: usize,
};

/// The plan's state now, for `dropSince`.
pub fn mark(plan: *const Plan) Mark {
    return .{ .files = plan.files.items.len, .links = plan.links.items.len };
}

/// Drops everything `owner` planned since `since`, as if it had planned nothing then: its
/// edits, and the files and links added since. Only `owner` may have planned since `since`.
pub fn dropSince(plan: *Plan, since: Mark, owner: []const u8) std.mem.Allocator.Error!void {
    for (plan.links.items[since.links..]) |link| {
        _ = plan.link_index.remove(link.path);
        plan.freeLink(link);
    }
    plan.links.shrinkRetainingCapacity(since.links);
    for (plan.files.items[since.files..]) |*file| {
        _ = plan.file_index.remove(file.path);
        plan.freeFile(file);
    }
    plan.files.shrinkRetainingCapacity(since.files);
    for (plan.files.items) |*file| try plan.dropEdits(file, owner);
}

/// Removes `owner`'s edits from `file` and updates `file.new`.
fn dropEdits(plan: *Plan, file: *File, owner: []const u8) std.mem.Allocator.Error!void {
    const before = file.edits.items.len;
    var kept: usize = 0;
    for (file.edits.items) |edit| {
        if (std.mem.eql(u8, edit.owner, owner)) {
            plan.freeEdit(edit);
        } else {
            file.edits.items[kept] = edit;
            kept += 1;
        }
    }
    if (kept == before) return;
    file.edits.shrinkRetainingCapacity(kept);
    // Only a whole-file write makes a file executable or grouped, and it clashes with every
    // other edit, so a file left without edits had both set by `owner`.
    if (kept == 0) {
        file.executable = false;
        if (file.group) |group| plan.allocator.free(group);
        file.group = null;
    }
    const new = try applyEdits(plan.allocator, file.current(), file.edits.items);
    plan.allocator.free(file.new);
    file.new = new;
}

/// Errors from `load`.
pub const LoadError = std.mem.Allocator.Error || std.Io.Dir.ReadFileAllocError;

/// The planned file at absolute `path`, reading what is there now when it is new to the plan.
/// Paths reaching one file through symbolic links give the same planned file, whose `path` is
/// the real one. The pointer is valid until the next `load` or `add`. Copies both paths.
pub fn load(plan: *Plan, path: []const u8, display_path: []const u8) LoadError!*File {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_path = plan.resolve(path, &buffer);
    if (plan.findPlanned(real_path)) |file| return file;
    const old = try plan.read(real_path);
    return plan.append(real_path, display_path, old, old != null and plan.isExecutable(real_path));
}

/// What `load` reads from disk for a file, read ahead of planning it so that many files can be
/// read at once. Owned by the plan's allocator until `loadPreloaded` or `freePreloaded` takes it.
pub const Preloaded = struct {
    /// The file's real path, as the plan indexes it.
    real_path: []u8,
    /// What the file holds now; null when it does not exist.
    old: ?[]u8,
    was_executable: bool,
};

/// Reads what `load` would for absolute `path`, without touching the plan, so several threads
/// may preload at once when the plan's allocator is thread-safe.
pub fn preload(plan: *const Plan, path: []const u8) LoadError!Preloaded {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_path = try plan.allocator.dupe(u8, plan.resolve(path, &buffer));
    errdefer plan.allocator.free(real_path);
    const old = try plan.read(real_path);
    return .{ .real_path = real_path, .old = old, .was_executable = old != null and plan.isExecutable(real_path) };
}

/// `load` for a file `preload` read; takes `preloaded`, which a file already planned ignores.
/// Copies `display_path`.
pub fn loadPreloaded(plan: *Plan, preloaded: Preloaded, display_path: []const u8) LoadError!*File {
    defer plan.allocator.free(preloaded.real_path);
    if (plan.findPlanned(preloaded.real_path)) |file| {
        if (preloaded.old) |old| plan.allocator.free(old);
        return file;
    }
    return plan.append(preloaded.real_path, display_path, preloaded.old, preloaded.was_executable);
}

/// Frees a `Preloaded` that is not planned after all.
pub fn freePreloaded(plan: *const Plan, preloaded: Preloaded) void {
    plan.allocator.free(preloaded.real_path);
    if (preloaded.old) |old| plan.allocator.free(old);
}

/// Like `load`, but a file that is neither on disk nor planned is null, and stays out of the
/// plan.
pub fn loadExisting(plan: *Plan, path: []const u8, display_path: []const u8) LoadError!?*File {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_path = plan.resolve(path, &buffer);
    if (plan.findPlanned(real_path)) |file| return file;
    const old = try plan.read(real_path) orelse return null;
    return try plan.append(real_path, display_path, old, plan.isExecutable(real_path));
}

/// `path` with its symbolic links resolved, so two paths reaching one file are planned as one:
/// the file's real path, else `resolveFolder`'s. Points into `buffer` or `path`.
fn resolve(plan: *const Plan, path: []const u8, buffer: *[std.Io.Dir.max_path_bytes]u8) []const u8 {
    if (std.Io.Dir.realPathFileAbsolute(plan.io, path, buffer)) |length| return buffer[0..length] else |_| {}
    return plan.resolveFolder(path, buffer);
}

/// `path` with the links in its folder resolved but not a link at `path` itself: the folder's
/// real path and the name, else `path` as given. Points into `buffer` or `path`.
fn resolveFolder(plan: *const Plan, path: []const u8, buffer: *[std.Io.Dir.max_path_bytes]u8) []const u8 {
    const folder = std.Io.Dir.path.dirname(path) orelse return path;
    const name = std.Io.Dir.path.basename(path);
    const length = std.Io.Dir.realPathFileAbsolute(plan.io, folder, buffer) catch return path;
    if (length + 1 + name.len > buffer.len) return path;
    buffer[length] = std.Io.Dir.path.sep;
    @memcpy(buffer[length + 1 ..][0..name.len], name);
    return buffer[0 .. length + 1 + name.len];
}

fn findPlanned(plan: *Plan, path: []const u8) ?*File {
    const index = plan.file_index.get(path) orelse return null;
    return &plan.files.items[index];
}

/// The file's contents, or null when it does not exist.
fn read(plan: *const Plan, path: []const u8) LoadError!?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(plan.io, path, plan.allocator, .limited(max_file_size)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

/// Whether the file at `path` has an execute bit; a file that can't be looked at has none.
fn isExecutable(plan: *const Plan, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(plan.io, path, .{}) catch return false;
    return stat.permissions.toMode() & executable_bits != 0;
}

/// The mode bits that let a file be run.
pub const executable_bits = 0o111;

/// Adds a file to the plan, taking ownership of `old`.
fn append(plan: *Plan, path: []const u8, display_path: []const u8, old: ?[]u8, was_executable: bool) LoadError!*File {
    errdefer if (old) |bytes| plan.allocator.free(bytes);
    const owned_path = try plan.allocator.dupe(u8, path);
    errdefer plan.allocator.free(owned_path);
    const owned_display_path = try plan.allocator.dupe(u8, display_path);
    errdefer plan.allocator.free(owned_display_path);
    const new = try plan.allocator.dupe(u8, old orelse "");
    errdefer plan.allocator.free(new);
    try plan.file_index.ensureUnusedCapacity(plan.allocator, 1);
    try plan.files.append(plan.allocator, .{ .path = owned_path, .display_path = owned_display_path, .old = old, .new = new, .was_executable = was_executable });
    plan.file_index.putAssumeCapacity(owned_path, plan.files.items.len - 1);
    return &plan.files.items[plan.files.items.len - 1];
}

/// Shows `file` in diffs and reports as part of the folder `group`, one line for all of them.
/// Copies `group`.
pub fn setGroup(plan: *Plan, file: *File, group: []const u8) std.mem.Allocator.Error!void {
    const owned = try plan.allocator.dupe(u8, group);
    if (file.group) |old| plan.allocator.free(old);
    file.group = owned;
}

/// Why what is at a link's path cannot be read, or is no link.
pub const OldTargetError = std.Io.Dir.ReadLinkError || error{
    /// Something other than a link is at the path; kosm replaces only links.
    NotALink,
};

/// Errors from `addLink`.
pub const LinkError = std.mem.Allocator.Error || OldTargetError || error{
    /// The path is already planned, as a file or as a link.
    AlreadyPlanned,
};

/// Plans a symbolic link at absolute `path` pointing to `target`, reading what is there now.
/// A path planned before, as a link or a file, is `error.AlreadyPlanned`. Copies every argument.
pub fn addLink(plan: *Plan, path: []const u8, display_path: []const u8, owner: []const u8, target: []const u8, group: ?[]const u8) LinkError!void {
    return plan.addPreloadedLink(try plan.preloadLink(path), path, display_path, owner, target, group);
}

/// What `addLink` reads from disk for a link, read ahead of planning it so that many links can
/// be read at once. Owned by the plan's allocator until `addPreloadedLink` or
/// `freePreloadedLink` takes it.
pub const PreloadedLink = struct {
    /// The link's path with the links in its folder resolved, as planned files are indexed.
    folder_resolved: []u8,
    /// What the link points to now, null when nothing is at its path.
    old_target: OldTargetError!?[]u8,
};

/// Reads what `addLink` would for absolute `path`, without touching the plan, so several
/// threads may preload at once when the plan's allocator is thread-safe.
pub fn preloadLink(plan: *const Plan, path: []const u8) std.mem.Allocator.Error!PreloadedLink {
    var real_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder_resolved = try plan.allocator.dupe(u8, plan.resolveFolder(path, &real_buffer));
    errdefer plan.allocator.free(folder_resolved);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const old_target: OldTargetError!?[]u8 = if (std.Io.Dir.readLinkAbsolute(plan.io, path, &buffer)) |length|
        try plan.allocator.dupe(u8, buffer[0..length])
    else |err| switch (err) {
        error.FileNotFound => null,
        error.NotLink => error.NotALink,
        else => |other| other,
    };
    return .{ .folder_resolved = folder_resolved, .old_target = old_target };
}

/// Frees a `PreloadedLink` that is not planned after all.
pub fn freePreloadedLink(plan: *const Plan, preloaded: PreloadedLink) void {
    plan.allocator.free(preloaded.folder_resolved);
    plan.freeOldTarget(preloaded.old_target);
}

fn freeOldTarget(plan: *const Plan, old_target: OldTargetError!?[]u8) void {
    const bytes = (old_target catch return) orelse return;
    plan.allocator.free(bytes);
}

/// `addLink` for a link `preloadLink` read at `path`; takes `preloaded`. Copies every other
/// argument.
pub fn addPreloadedLink(plan: *Plan, preloaded: PreloadedLink, path: []const u8, display_path: []const u8, owner: []const u8, target: []const u8, group: ?[]const u8) LinkError!void {
    // A link replaces what is at its path, so a file planned where the link points is no clash.
    const planned = plan.file_index.contains(preloaded.folder_resolved) or plan.link_index.contains(path);
    plan.allocator.free(preloaded.folder_resolved);
    if (planned) {
        plan.freeOldTarget(preloaded.old_target);
        return error.AlreadyPlanned;
    }
    var link: Link = .{ .path = "", .display_path = "", .target = "", .old_target = try preloaded.old_target, .owner = "", .group = null };
    errdefer plan.freeLink(link);
    link.path = try plan.allocator.dupe(u8, path);
    link.display_path = try plan.allocator.dupe(u8, display_path);
    link.target = try plan.allocator.dupe(u8, target);
    link.owner = try plan.allocator.dupe(u8, owner);
    if (group) |bytes| link.group = try plan.allocator.dupe(u8, bytes);
    try plan.link_index.ensureUnusedCapacity(plan.allocator, 1);
    try plan.links.append(plan.allocator, link);
    plan.link_index.putAssumeCapacity(link.path, plan.links.items.len - 1);
}

fn freeLink(plan: *Plan, link: Link) void {
    plan.allocator.free(link.path);
    plan.allocator.free(link.display_path);
    plan.allocator.free(link.target);
    if (link.old_target) |old_target| plan.allocator.free(old_target);
    plan.allocator.free(link.owner);
    if (link.group) |group| plan.allocator.free(group);
}

/// The planned link at absolute `path`, if any.
pub fn findLink(plan: *const Plan, path: []const u8) ?*const Link {
    const index = plan.link_index.get(path) orelse return null;
    return &plan.links.items[index];
}

/// Errors from `addEdit`.
pub const EditError = std.mem.Allocator.Error || error{EditsOverlap};

/// Plans `edit` in `file` and updates `file.new`. An edit clashing with a planned one is
/// `error.EditsOverlap`; `File.clash` names it. Copies the edit's slices.
pub fn addEdit(plan: *Plan, file: *File, edit: Edit) EditError!void {
    std.debug.assert(edit.start <= edit.end and edit.end <= file.current().len);
    if (file.clash(edit) != null) return error.EditsOverlap;
    const owned = try plan.copyEdit(edit);
    errdefer plan.freeEdit(owned);
    try file.edits.append(plan.allocator, owned);
    errdefer _ = file.edits.pop();
    const new = try applyEdits(plan.allocator, file.current(), file.edits.items);
    plan.allocator.free(file.new);
    file.new = new;
}

/// Errors from `add`.
pub const AddError = LoadError || EditError;

/// Plans `content` as the whole of the file at absolute `path`. Copies every argument.
pub fn add(plan: *Plan, path: []const u8, display_path: []const u8, owner: []const u8, content: []const u8) AddError!void {
    const file = try plan.load(path, display_path);
    try plan.addEdit(file, .{ .target = .whole_file, .start = 0, .end = file.current().len, .content = content, .owner = owner });
}

/// The planned file at absolute `path`, or reached through it by symbolic links, if any.
pub fn find(plan: *const Plan, path: []const u8) ?*const File {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const index = plan.file_index.get(plan.resolve(path, &buffer)) orelse return null;
    return &plan.files.items[index];
}

/// Whether committing would change anything on disk.
pub fn hasChanges(plan: *const Plan) bool {
    for (plan.files.items) |file| {
        if (file.changed()) return true;
    }
    for (plan.links.items) |link| {
        if (link.changed()) return true;
    }
    return false;
}

/// The changed files and links of one group, counted for diffs and reports.
pub const GroupCount = struct {
    group: []const u8,
    files: usize = 0,
    links: usize = 0,

    /// Prints `<group>: 3 files and 1 link`, leaving out a kind with none.
    pub fn format(count: GroupCount, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s}: ", .{count.group});
        if (count.files != 0) try writer.print("{d} file{s}", .{ count.files, plural(count.files) });
        if (count.files != 0 and count.links != 0) try writer.writeAll(" and ");
        if (count.links != 0) try writer.print("{d} link{s}", .{ count.links, plural(count.links) });
    }

    fn plural(number: usize) []const u8 {
        return if (number == 1) "" else "s";
    }
};

/// Every group with changes, in the order first planned. Caller frees the slice; the names
/// belong to the plan.
pub fn changedGroups(plan: *const Plan, allocator: std.mem.Allocator) std.mem.Allocator.Error![]GroupCount {
    var counts: std.ArrayList(GroupCount) = .empty;
    errdefer counts.deinit(allocator);
    for (plan.files.items) |file| {
        const group = file.group orelse continue;
        if (file.changed()) (try countFor(allocator, &counts, group)).files += 1;
    }
    for (plan.links.items) |link| {
        const group = link.group orelse continue;
        if (link.changed()) (try countFor(allocator, &counts, group)).links += 1;
    }
    return counts.toOwnedSlice(allocator);
}

fn countFor(allocator: std.mem.Allocator, counts: *std.ArrayList(GroupCount), group: []const u8) std.mem.Allocator.Error!*GroupCount {
    for (counts.items) |*count| {
        if (std.mem.eql(u8, count.group, group)) return count;
    }
    try counts.append(allocator, .{ .group = group });
    return &counts.items[counts.items.len - 1];
}

fn copyEdit(plan: *Plan, edit: Edit) std.mem.Allocator.Error!Edit {
    var owned = edit;
    owned.content = try plan.allocator.dupe(u8, edit.content);
    errdefer plan.allocator.free(owned.content);
    owned.owner = try plan.allocator.dupe(u8, edit.owner);
    errdefer plan.allocator.free(owned.owner);
    if (edit.target == .block) owned.target = .{ .block = try plan.allocator.dupe(u8, edit.target.block) };
    return owned;
}

fn freeEdit(plan: *Plan, edit: Edit) void {
    plan.allocator.free(edit.content);
    plan.allocator.free(edit.owner);
    if (edit.target == .block) plan.allocator.free(edit.target.block);
}

/// `old` with every edit applied. Edits never overlap; insertions at one offset keep the order
/// they were planned in, and come before a range starting there.
fn applyEdits(allocator: std.mem.Allocator, old: []const u8, edits: []const Edit) std.mem.Allocator.Error![]u8 {
    const order = try allocator.alloc(usize, edits.len);
    defer allocator.free(order);
    for (order, 0..) |*index, position| index.* = position;
    std.sort.insertion(usize, order, edits, startsBefore);

    var new: std.ArrayList(u8) = .empty;
    errdefer new.deinit(allocator);
    var cursor: usize = 0;
    for (order) |index| {
        const edit = edits[index];
        try new.appendSlice(allocator, old[cursor..edit.start]);
        try new.appendSlice(allocator, edit.content);
        cursor = edit.end;
    }
    try new.appendSlice(allocator, old[cursor..]);
    return new.toOwnedSlice(allocator);
}

fn startsBefore(edits: []const Edit, left: usize, right: usize) bool {
    if (edits[left].start != edits[right].start) return edits[left].start < edits[right].start;
    return edits[left].end < edits[right].end;
}

const testing = std.testing;

test "edits apply by position whatever order they were planned in" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.conf", .data = "0123456789" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    const path = try std.Io.Dir.path.join(testing.allocator, &.{ buffer[0..length], "a.conf" });
    defer testing.allocator.free(path);

    var plan: Plan = .init(testing.allocator, testing.io);
    defer plan.deinit();
    const file = try plan.load(path, "~/a.conf");
    try plan.addEdit(file, .{ .target = .{ .block = "late" }, .start = 6, .end = 8, .content = "B", .owner = "one" });
    try plan.addEdit(file, .{ .target = .{ .block = "end1" }, .start = 10, .end = 10, .content = "X", .owner = "two" });
    try plan.addEdit(file, .{ .target = .{ .block = "early" }, .start = 1, .end = 3, .content = "AAA", .owner = "two" });
    try plan.addEdit(file, .{ .target = .{ .block = "end2" }, .start = 10, .end = 10, .content = "Y", .owner = "one" });
    try plan.addEdit(file, .{ .target = .{ .block = "at" }, .start = 6, .end = 6, .content = "i", .owner = "one" });
    try testing.expectEqualStrings("0AAA345iB89XY", file.new);
    try testing.expectEqualStrings("", file.owner());

    try testing.expectError(error.EditsOverlap, plan.addEdit(file, .{ .target = .{ .block = "other" }, .start = 2, .end = 4, .content = "", .owner = "three" }));
    try testing.expectEqualStrings("one", file.clash(.{ .target = .whole_file, .start = 0, .end = 10, .content = "", .owner = "three" }).?.owner);
    try testing.expectEqualStrings("0AAA345iB89XY", file.new);
}

test "dropSince leaves the plan as it was before the owner planned" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shared.conf", .data = "0123456789" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    const shared = try std.Io.Dir.path.join(testing.allocator, &.{ buffer[0..length], "shared.conf" });
    defer testing.allocator.free(shared);
    const own = try std.Io.Dir.path.join(testing.allocator, &.{ buffer[0..length], "own.conf" });
    defer testing.allocator.free(own);
    const link = try std.Io.Dir.path.join(testing.allocator, &.{ buffer[0..length], "own.link" });
    defer testing.allocator.free(link);

    var plan: Plan = .init(testing.allocator, testing.io);
    defer plan.deinit();
    const file = try plan.load(shared, "~/shared.conf");
    try plan.addEdit(file, .{ .target = .{ .block = "first" }, .start = 1, .end = 2, .content = "A", .owner = "first" });

    const before = plan.mark();
    try plan.addEdit(file, .{ .target = .{ .block = "second" }, .start = 5, .end = 6, .content = "B", .owner = "second" });
    try plan.add(own, "~/own.conf", "second", "new");
    try plan.addLink(link, "~/own.link", "second", "/target", null);
    try testing.expectEqualStrings("0A234B6789", plan.files.items[0].new);

    try plan.dropSince(before, "second");
    try testing.expectEqual(1, plan.files.items.len);
    try testing.expectEqual(0, plan.links.items.len);
    try testing.expectEqual(1, plan.files.items[0].edits.items.len);
    try testing.expectEqualStrings("0A23456789", plan.files.items[0].new);
    try testing.expect(plan.find(own) == null);
    try testing.expect(plan.findLink(link) == null);
}

test "dropSince clears what a whole-file write set on a file planned before" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "run.sh", .data = "old" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    const path = try std.Io.Dir.path.join(testing.allocator, &.{ buffer[0..length], "run.sh" });
    defer testing.allocator.free(path);

    var plan: Plan = .init(testing.allocator, testing.io);
    defer plan.deinit();
    const file = try plan.load(path, "~/run.sh");
    const before = plan.mark();
    try plan.addEdit(file, .{ .target = .whole_file, .start = 0, .end = 3, .content = "new", .owner = "script" });
    file.executable = true;
    try plan.setGroup(file, "~/scripts");

    try plan.dropSince(before, "script");
    try testing.expect(!plan.files.items[0].changed());
    try testing.expectEqual(null, plan.files.items[0].group);
}
