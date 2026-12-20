//! What an app's `apply` writes through. Every call only plans; nothing reaches the
//! disk until kosm commits the whole plan. Kosm sets the fields; apps only call methods.

const Output = @This();

const std = @import("std");
const Adapter = @import("Adapter.zig");
const Format = @import("Format.zig");
const Diagnostics = @import("Diagnostics.zig");
const Warnings = @import("Warnings.zig");
const Plan = @import("Plan.zig");
const Theme = @import("Theme.zig");
const template_writer = @import("template.zig");
const block_writer = @import("block.zig");
const value = @import("value.zig");
const glob = @import("glob.zig");
const planning = @import("Output/planning.zig");
const Places = @import("Places.zig");
const parallel_work = @import("parallel_work.zig");

/// Scratch memory for one apply; kosm frees it all afterwards (an arena).
allocator: std.mem.Allocator,
/// Absolute home directory that `~` expands to.
home: []const u8,
/// The folders a file path may start from: `~~/`, `~~kosmos/` (the applied kosmos' folder, where
/// a relative path starts too, so a project's site files land beside its kosmos) and `~~<name>/`.
/// Null refuses relative paths and every `~~` form.
places: ?Places = null,
/// Every adapter the applied kosmos can use: from packages, adapters/ and the locals it reaches.
adapters: []const Adapter,
/// Names in `adapters` that two packages export as different adapters; using one fails.
adapter_clashes: []const AdapterClash = &.{},
plan: *Plan,
diagnostics: *Diagnostics,
/// What the apply reports without failing.
warnings: *Warnings,
/// The app being applied, as its path in the kosmos tree ("terminal.kitty").
app: []const u8,
/// The name kosm applies the kosmos under (`krystallos`, `krystallos.dark`), set by kosm.
/// Empty outside an apply, where `displayName` and `namedFile` fail when they need it.
kosmos: []const u8 = "",
/// Whether this is the copy `parallel` hands its work, through which nothing may be planned.
in_parallel_work: bool = false,

/// An adapter name two packages export.
pub const AdapterClash = @import("Output/AdapterClash.zig");
/// Options for `generate`.
pub const GenerateOptions = @import("Output/GenerateOptions.zig");
/// Options for `block`.
pub const BlockOptions = @import("Output/BlockOptions.zig");
/// Options for `templateValue`.
pub const TemplateOptions = @import("Output/TemplateOptions.zig");
/// Options for `templateBlockValue`.
pub const TemplateBlockOptions = @import("Output/TemplateBlockOptions.zig");
/// Options for `verbatim`.
pub const VerbatimOptions = @import("Output/VerbatimOptions.zig");
/// Options for `link`.
pub const LinkOptions = @import("Output/LinkOptions.zig");
/// One file or link `tree` found.
pub const TreeEntry = @import("Output/TreeEntry.zig");
/// Options for `edit`.
pub const EditOptions = @import("Output/EditOptions.zig");
/// Options for `find`.
pub const FindOptions = @import("Output/FindOptions.zig");
/// The files `edit` picked, and the calls setting values in them by path.
pub const Selection = @import("Output/Selection.zig");
/// One value a path matched, from the escape hatch.
pub const Match = @import("Output/Match.zig");
/// Which of a path's matches `Selection.setOptions` sets.
pub const Cardinality = @import("Output/Cardinality.zig").Cardinality;

/// Errors from writing; `diagnostics` holds the message.
pub const Error = error{
    InvalidPath,
    UnknownLanguage,
    AmbiguousLanguage,
    MissingCapability,
    InvalidFormat,
    UnsupportedValue,
    MissingValue,
    InvalidBlock,
    EditsOverlap,
    ReadFailed,
    NoFile,
    InvalidSyntax,
    InvalidKeyPath,
    NoMatch,
    TooManyMatches,
    IndexOutOfRange,
    InvalidIndices,
    NotAList,
    NotATable,
    KeyExists,
    NoValue,
    /// `kosmos` is empty and a name needed it.
    NoKosmosName,
    /// An app called `fail`.
    AppFailed,
    /// `link` found a file or folder where the link goes.
    NotALink,
    /// A template known only at run time names nothing, or a table, or leaves a brace open.
    InvalidTemplate,
    /// Work given to `parallel` tried to plan a file or link.
    PlannedInParallelWork,
    OutOfMemory,
};

/// Reports something that doesn't fail the apply, printed with the kosmos, app and `file` like
/// an error. `file` is the file it is about, as the app writes it, or empty.
pub fn warn(output: *Output, file: []const u8, comptime format: []const u8, arguments: anytype) Error!void {
    try output.warnings.add(output.app, try output.allocator.dupe(u8, file), format, arguments);
}

/// Fails the apply with a message, printed with the kosmos, app and `file` like kosm's own
/// errors; nothing is written. `file` is the file it is about, as the app writes it, or
/// empty. Use it as `return output.fail(file, "message {s}", .{...});`.
pub fn fail(output: *Output, file: []const u8, comptime format: []const u8, arguments: anytype) Error {
    return planning.fail(output, error.AppFailed, file, format, arguments);
}

/// The name a program shows for the kosmos: `name` (an app's copy of `Theme.name`), or the
/// name kosm applies the kosmos under when it is null. `file` is the file it is for, for errors.
pub fn displayName(output: *Output, file: []const u8, name: ?[]const u8) Error![]const u8 {
    return name orelse output.kosmosName(file);
}

/// `path` with each `{name}` replaced as `files` says: by `kosm` (`.shared`) or by the name kosm
/// applies the kosmos under (`.per_kosmos`). For files a program picks by name; a path without
/// `{name}` is returned as is.
pub fn namedFile(output: *Output, path: []const u8, files: Theme.Files) Error![]const u8 {
    const placeholder = "{name}";
    if (std.mem.find(u8, path, placeholder) == null) return path;
    const name = switch (files) {
        .shared => "kosm",
        .per_kosmos => try output.kosmosName(path),
    };
    return std.mem.replaceOwned(u8, output.allocator, path, placeholder, name);
}

fn kosmosName(output: *Output, file: []const u8) Error![]const u8 {
    if (output.kosmos.len == 0)
        return planning.fail(output, error.NoKosmosName, file, "the kosmos' name is unknown here, so it cannot name the file or be shown", .{});
    return output.kosmos;
}

/// Writes a whole file from `values`, a plain struct the adapter serializes.
pub fn generate(output: *Output, options: GenerateOptions, values: anytype) Error!void {
    const path = try output.resolvePath(options.file);
    const adapter = try output.findAdapter(options.file, options.lang);
    if (adapter.serialize == null)
        return planning.fail(output, error.MissingCapability, options.file, "adapter '{s}' cannot write whole files (it has no serialize)", .{adapter.name});
    const content = try output.serialize(options.file, adapter, options.format, values);
    try output.addFile(options.file, path, content);
}

/// `generate` for values built at run time, as a script builds them: `values` is a table.
pub fn generateValue(output: *Output, options: GenerateOptions, values: value.Value) Error!void {
    return output.generate(options, values);
}

/// Writes `options.content` as a whole file, byte for byte, with no adapter: for files kosm
/// only carries, such as a browser extension's scripts or a launcher.
pub fn verbatim(output: *Output, options: VerbatimOptions) Error!void {
    const path = try output.resolvePath(options.file);
    try output.addFile(options.file, path, options.content);
    if (options.executable or options.group != null) {
        const planned = output.plan.load(path, options.file) catch |err| return output.failRead(options.file, err);
        if (options.executable) planned.executable = true;
        if (options.group) |group| try output.plan.setGroup(planned, group);
    }
}

/// Makes `options.file` a symbolic link to `options.target`. Only a link is ever replaced: a
/// file or folder where the link goes is an error, and so is a path another call writes.
pub fn link(output: *Output, options: LinkOptions) Error!void {
    try output.checkPlanning(options.file);
    const path = try output.resolvePath(options.file);
    output.plan.addLink(path, options.file, output.app, options.target, options.group) catch |err|
        return output.failLink(options.file, path, err);
}

fn failLink(output: *Output, file: []const u8, path: []const u8, err: Plan.LinkError) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotALink => planning.fail(output, error.NotALink, file, "is not a link; kosm replaces only links, so move it away first", .{}),
        error.AlreadyPlanned => output.failPlannedTwice(file, path),
        else => planning.fail(output, error.ReadFailed, file, "cannot read the link: {s}", .{@errorName(err)}),
    };
}

/// `verbatim` for many files: what is on disk now is read for all of them at once, spread over
/// the machine's cores, then each is planned in order, as `verbatim` plans it.
pub fn verbatimAll(output: *Output, files: []const VerbatimOptions) Error!void {
    if (files.len == 0) return;
    try output.checkPlanning(files[0].file);
    const paths = try output.allocator.alloc([]const u8, files.len);
    for (files, paths) |options, *path| path.* = try output.resolvePath(options.file);
    const preloaded = try output.allocator.alloc(Plan.LoadError!Plan.Preloaded, files.len);
    parallel_work.run(output.plan.io, files.len, Preloading{ .plan = output.plan, .paths = paths, .files = preloaded }, Preloading.file);
    var next: usize = 0;
    defer for (preloaded[next..]) |result| if (result) |on_disk| output.plan.freePreloaded(on_disk) else |_| {};
    while (next < files.len) {
        const index = next;
        next += 1;
        const options = files[index];
        const on_disk = preloaded[index] catch |err| return output.failRead(options.file, err);
        if (output.plan.findLink(paths[index]) != null) {
            output.plan.freePreloaded(on_disk);
            return output.failPlannedTwice(options.file, paths[index]);
        }
        const planned = output.plan.loadPreloaded(on_disk, options.file) catch |err| return output.failRead(options.file, err);
        try output.addEdit(planned, .{ .target = .whole_file, .start = 0, .end = planned.current().len, .content = options.content, .owner = output.app });
        if (options.executable) planned.executable = true;
        if (options.group) |group| try output.plan.setGroup(planned, group);
    }
}

/// `link` for many links: what is at their paths now is read for all of them at once, spread
/// over the machine's cores, then each is planned in order, as `link` plans it.
pub fn linkAll(output: *Output, links: []const LinkOptions) Error!void {
    if (links.len == 0) return;
    try output.checkPlanning(links[0].file);
    const paths = try output.allocator.alloc([]const u8, links.len);
    for (links, paths) |options, *path| path.* = try output.resolvePath(options.file);
    const preloaded = try output.allocator.alloc(std.mem.Allocator.Error!Plan.PreloadedLink, links.len);
    parallel_work.run(output.plan.io, links.len, Preloading{ .plan = output.plan, .paths = paths, .links = preloaded }, Preloading.link);
    var next: usize = 0;
    defer for (preloaded[next..]) |result| if (result) |on_disk| output.plan.freePreloadedLink(on_disk) else |_| {};
    while (next < links.len) {
        const index = next;
        next += 1;
        const options = links[index];
        const on_disk = try preloaded[index];
        output.plan.addPreloadedLink(on_disk, paths[index], options.file, output.app, options.target, options.group) catch |err|
            return output.failLink(options.file, paths[index], err);
    }
}

/// Reads ahead for `verbatimAll` and `linkAll`, one path an item.
const Preloading = struct {
    plan: *const Plan,
    paths: []const []const u8,
    files: []Plan.LoadError!Plan.Preloaded = &.{},
    links: []std.mem.Allocator.Error!Plan.PreloadedLink = &.{},

    fn file(preloading: Preloading, _: usize, index: usize) void {
        preloading.files[index] = preloading.plan.preload(preloading.paths[index]);
    }

    fn link(preloading: Preloading, _: usize, index: usize) void {
        preloading.links[index] = preloading.plan.preloadLink(preloading.paths[index]);
    }
};

/// Runs `work(context, item_output, &item)` for every item of `items` at once, spread over the
/// machine's cores: for reading and computing many files, such as recoloring an icon theme.
/// Through `item_output`, `work` may `read`, `tree`, `warn`, `fail` and allocate, but not plan:
/// plan its results once `parallel` returns, in order. The first item in order that fails
/// fails the call, with its message, as if the items had run one after another; warnings keep
/// the items' order.
pub fn parallel(output: *Output, comptime Item: type, items: []Item, context: anytype, comptime work: fn (@TypeOf(context), *Output, *Item) Error!void) Error!void {
    if (items.len == 0) return;
    const failures = try output.allocator.alloc(ParallelFailure, parallel_work.workerCount(items.len));
    @memset(failures, .{});
    const warnings = try output.allocator.alloc(Warnings, items.len);
    @memset(warnings, .init(output.warnings.allocator));
    var first_failed: std.atomic.Value(usize) = .init(std.math.maxInt(usize));
    const Run = struct {
        output: *Output,
        items: []Item,
        context: @TypeOf(context),
        failures: []ParallelFailure,
        warnings: []Warnings,
        first_failed: *std.atomic.Value(usize),

        fn one(run: @This(), worker: usize, index: usize) void {
            // Items after a failed one would not have run one after another.
            if (index > run.first_failed.load(.monotonic)) return;
            var item_output = run.output.*;
            item_output.diagnostics = &run.failures[worker].diagnostics;
            item_output.warnings = &run.warnings[index];
            item_output.in_parallel_work = true;
            work(run.context, &item_output, &run.items[index]) catch |err| {
                run.failures[worker].failed = .{ .index = index, .err = err };
                _ = run.first_failed.fetchMin(index, .monotonic);
            };
        }
    };
    parallel_work.run(output.plan.io, items.len, Run{
        .output = output,
        .items = items,
        .context = context,
        .failures = failures,
        .warnings = warnings,
        .first_failed = &first_failed,
    }, Run.one);
    const failed_index = first_failed.load(.monotonic);
    for (warnings[0..@min(items.len, failed_index +| 1)]) |item_warnings|
        try output.warnings.items.appendSlice(output.warnings.allocator, item_warnings.items.items);
    for (failures) |failure| {
        const failed = failure.failed orelse continue;
        if (failed.index != failed_index) continue;
        const recorded = failure.diagnostics;
        output.diagnostics.set(recorded.app, recorded.file, "{s}", .{recorded.message()});
        return failed.err;
    }
}

/// What a worker of `parallel` records when an item fails. A worker takes items in order and
/// stops after a failure, so it records at most one.
const ParallelFailure = struct {
    diagnostics: Diagnostics = .{},
    failed: ?struct { index: usize, err: Error } = null,
};

/// Fails when planning through the copy of `Output` that `parallel` hands its work.
fn checkPlanning(output: *Output, file: []const u8) Error!void {
    if (output.in_parallel_work)
        return planning.fail(output, error.PlannedInParallelWork, file, "work given to parallel cannot plan; plan its results once parallel returns", .{});
}

/// The contents of the existing file `file` (`~/...` or absolute) as it is on disk now, for
/// building files from others (an installed icon theme, recolored). Nothing planned is seen. A
/// missing file is an error.
pub fn read(output: *Output, file: []const u8) Error![]const u8 {
    const path = try output.resolvePath(file);
    return std.Io.Dir.cwd().readFileAlloc(output.plan.io, path, output.allocator, .limited(Plan.max_file_size)) catch |err|
        output.failRead(file, err);
}

/// Every file and link below the folder `directory` (`~/...` or absolute), at any depth, sorted
/// by path. Folders are not listed and links are not followed; anything else (a socket) is an
/// error.
pub fn tree(output: *Output, directory: []const u8) Error![]const TreeEntry {
    const path = try output.resolvePath(directory);
    const io = output.plan.io;
    var folder = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err|
        return planning.fail(output, error.ReadFailed, directory, "cannot open the folder: {s}", .{@errorName(err)});
    defer folder.close(io);
    var walker = try folder.walk(output.allocator);
    defer walker.deinit();
    var entries: std.ArrayList(TreeEntry) = .empty;
    while (true) {
        const entry = walker.next(io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return planning.fail(output, error.ReadFailed, directory, "cannot read the folder: {s}", .{@errorName(err)}),
        } orelse break;
        const target: ?[]const u8 = switch (entry.kind) {
            .directory => continue,
            .file => null,
            .sym_link => blk: {
                var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const length = entry.dir.readLink(io, entry.basename, &buffer) catch |err|
                    return planning.fail(output, error.ReadFailed, directory, "cannot read the link {s}: {s}", .{ entry.path, @errorName(err) });
                break :blk try output.allocator.dupe(u8, buffer[0..length]);
            },
            else => return planning.fail(output, error.ReadFailed, directory, "{s} is neither a file, a link nor a folder", .{entry.path}),
        };
        try entries.append(output.allocator, .{ .path = try output.allocator.dupe(u8, entry.path), .target = target });
    }
    std.mem.sort(TreeEntry, entries.items, {}, pathBefore);
    return entries.items;
}

fn pathBefore(_: void, left: TreeEntry, right: TreeEntry) bool {
    return std.mem.lessThan(u8, left.path, right.path);
}

/// Fails for a path planned both as a link and as a file, or twice as a link, naming the app
/// planning it first.
fn failPlannedTwice(output: *Output, file: []const u8, path: []const u8) Error {
    if (output.plan.findLink(path)) |planned|
        return planning.fail(output, error.EditsOverlap, file, "app '{s}' makes this path a link; two apps cannot write the same path", .{planned.owner});
    const owner = if (output.plan.find(path)) |planned| planned.owner() else "";
    return planning.fail(output, error.EditsOverlap, file, "app '{s}' writes this file; two apps cannot write the same path", .{owner});
}

/// Writes `values`, serialized like `generate`'s, as block `options.id` of a file the user
/// otherwise writes by hand. The rest of the file is kept byte for byte; a missing
/// block is appended, a missing file created (or skipped, `options.missing`). Needs an adapter
/// with `comment` and `serialize`.
pub fn block(output: *Output, options: BlockOptions, values: anytype) Error!void {
    const path = try output.resolvePath(options.file);
    const adapter = try output.findAdapter(options.file, options.lang);
    const comment = try output.blockComment(options.file, adapter);
    if (adapter.serialize == null)
        return planning.fail(output, error.MissingCapability, options.file, "adapter '{s}' cannot write data blocks (it has no serialize)", .{adapter.name});
    try output.checkBlockId(options.file, options.id);
    const content = try output.serialize(options.file, adapter, options.format, values);
    try output.planBlock(options, path, comment, content);
}

/// `block` for values built at run time, as a script builds them: `values` is a table.
pub fn blockValue(output: *Output, options: BlockOptions, values: value.Value) Error!void {
    return output.block(options, values);
}

/// Writes a template, resolved against `app`'s fields like `template`'s, as block
/// `options.id` of a file the user otherwise writes by hand. `options` is
/// `.{ .file, .id, .text }` plus optional `.lang`, `.format` and `.missing`, as in `BlockOptions`;
/// `.text` must be comptime. Needs an adapter with `comment`.
pub fn templateBlock(output: *Output, app: anytype, options: anytype) Error!void {
    const Options = @TypeOf(options);
    comptime checkTemplateBlockOptions(Options);
    const resolved: BlockOptions = .{
        .file = options.file,
        .id = options.id,
        .lang = if (@hasField(Options, "lang")) options.lang else null,
        .format = if (@hasField(Options, "format")) options.format else .{},
        .missing = if (@hasField(Options, "missing")) options.missing else .create,
    };
    const path = try output.resolvePath(resolved.file);
    const adapter = try output.findAdapter(resolved.file, resolved.lang);
    const comment = try output.blockComment(resolved.file, adapter);
    try output.checkBlockId(resolved.file, resolved.id);
    const format = try output.checkFormat(resolved.file, resolved.format.orElse(adapter.default_format).resolve());

    var content: std.Io.Writer.Allocating = .init(output.allocator);
    defer content.deinit();
    var failure: template_writer.Failure = .{};
    const name = comptime if (isComptimeField(Options, "file")) options.file else "template block";
    template_writer.render(&content.writer, name, options.text, app, format, &failure) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.MissingValue => return planning.fail(output, error.MissingValue, resolved.file, "block '{s}', template line {d}: kosm.{s} is null", .{ resolved.id, failure.line, failure.path }),
        // checkFormat already wrote this color format once.
        error.InvalidColorFormat => unreachable,
    };
    try output.planBlock(resolved, path, comment, content.written());
}

/// `templateBlock` for a template known only at run time, as a script gives it: its
/// placeholders resolve against `values`, a table, and a path naming nothing fails the apply.
pub fn templateBlockValue(output: *Output, options: TemplateBlockOptions, values: value.Value) Error!void {
    const resolved: BlockOptions = .{ .file = options.file, .id = options.id, .lang = options.lang, .format = options.format, .missing = options.missing };
    const path = try output.resolvePath(resolved.file);
    const adapter = try output.findAdapter(resolved.file, resolved.lang);
    const comment = try output.blockComment(resolved.file, adapter);
    try output.checkBlockId(resolved.file, resolved.id);
    const format = try output.checkFormat(resolved.file, resolved.format.orElse(adapter.default_format).resolve());
    const content = try output.renderValue(resolved.file, try output.allocator.print("block '{s}', template", .{resolved.id}), options.text, values, format);
    try output.planBlock(resolved, path, comment, content);
}

/// `template` for a template known only at run time, as a script gives it: its placeholders
/// resolve against `values`, a table, and a path naming nothing fails the apply.
pub fn templateValue(output: *Output, options: TemplateOptions, values: value.Value) Error!void {
    const path = try output.resolvePath(options.file);
    const format = try output.checkFormat(options.file, try output.templateFormat(options));
    const content = try output.renderValue(options.file, "template", options.text, values, format);
    try output.addFile(options.file, path, content);
}

/// `text` with its placeholders resolved against `values`; `place` names the template in
/// failures ("template", "block 'kosm', template").
fn renderValue(output: *Output, file: []const u8, place: []const u8, text: []const u8, values: value.Value, format: Format.Resolved) Error![]const u8 {
    var content: std.Io.Writer.Allocating = .init(output.allocator);
    errdefer content.deinit();
    var failure: template_writer.ValueFailure = .{};
    template_writer.renderValue(&content.writer, text, values, format, &failure) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.InvalidTemplate => if (failure.path.len == 0)
            return planning.fail(output, error.InvalidTemplate, file, "{s} line {d}: {s}", .{ place, failure.line, failure.reason() })
        else
            return planning.fail(output, error.InvalidTemplate, file, "{s} line {d}: kosm.{s}: {s}", .{ place, failure.line, failure.path, failure.reason() }),
        // checkFormat already wrote this color format once.
        error.InvalidColorFormat => unreachable,
    };
    return content.toOwnedSlice();
}

fn blockComment(output: *Output, file: []const u8, adapter: Adapter) Error!Adapter.Comment {
    return adapter.comment orelse
        planning.fail(output, error.MissingCapability, file, "adapter '{s}' cannot write blocks (it has no comment syntax)", .{adapter.name});
}

fn checkBlockId(output: *Output, file: []const u8, id: []const u8) Error!void {
    if (!block_writer.isValidId(id))
        return planning.fail(output, error.InvalidBlock, file, "block id '{s}' may only hold letters, digits, _, - and .", .{id});
}

/// Plans `content` as block `options.id` of the file at absolute `path`.
fn planBlock(output: *Output, options: BlockOptions, path: []const u8, comment: Adapter.Comment, content: []const u8) Error!void {
    var failure: block_writer.Failure = .{};
    block_writer.checkContent(content, comment, &failure) catch
        return planning.fail(output, error.InvalidBlock, options.file, "block '{s}', line {d} of its content: {s}", .{ options.id, failure.line, failure.problem.describe() });
    try output.checkPlanning(options.file);
    const file = switch (options.missing) {
        .create => output.plan.load(path, options.file) catch |err| return output.failRead(options.file, err),
        .skip => output.plan.loadExisting(path, options.file) catch |err| return output.failRead(options.file, err),
    } orelse return output.warn(
        options.file,
        "does not exist, so block '{s}' is not written; apply again once it exists, or add the block's lines yourself:\n{s}",
        .{ options.id, std.mem.trimEnd(u8, content, "\n") },
    );
    const current = file.current();
    const found = block_writer.find(output.allocator, current, comment, options.id, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBlock => return planning.fail(output, error.InvalidBlock, options.file, "line {d}: {s}", .{ failure.line, failure.problem.describe() }),
    };
    if (found) |contents| {
        const new_content = if (content.len != 0 and content[content.len - 1] != '\n')
            try std.mem.concat(output.allocator, u8, &.{ content, "\n" })
        else
            content;
        return output.addEdit(file, .{ .target = .{ .block = options.id }, .start = contents.start, .end = contents.end, .content = new_content, .owner = output.app });
    }

    var appended: std.Io.Writer.Allocating = .init(output.allocator);
    defer appended.deinit();
    const needs_newline = current.len != 0 and current[current.len - 1] != '\n' and !file.insertsAt(current.len);
    if (needs_newline) appended.writer.writeByte('\n') catch return error.OutOfMemory;
    block_writer.write(&appended.writer, comment, options.id, content) catch return error.OutOfMemory;
    try output.addEdit(file, .{ .target = .{ .block = options.id }, .start = current.len, .end = current.len, .content = appended.written(), .owner = output.app });
}

/// Picks the existing files matching `options.files` to set values in by path. Matching none
/// is `error.NoFile`, which skips the app with a warning, as `find` says.
/// Each file is parsed once, now; a file that does not parse is an error naming its line.
/// Needs an adapter with `parser` and `format`.
pub fn edit(output: *Output, options: EditOptions) Error!Selection {
    const adapter = try output.findAdapter(options.files, options.lang);
    if (adapter.parser == null)
        return planning.fail(output, error.MissingCapability, options.files, "adapter '{s}' cannot edit files (it has no parser)", .{adapter.name});
    if (adapter.format == null)
        return planning.fail(output, error.MissingCapability, options.files, "adapter '{s}' cannot edit files (it has no format)", .{adapter.name});
    const format = try output.checkFormat(options.files, options.format.orElse(adapter.default_format).resolve());

    try output.checkPlanning(options.files);
    const found = try output.expand(options.files, options.exclude);
    if (found.len == 0) return planning.failNoFile(output, options.files, "matches no file; edit only changes files that exist", .{});

    const files = try output.allocator.alloc(Selection.File, found.len);
    for (found, files) |file, *selected| {
        const display_path = try output.displayPath(file.path);
        const planned = output.plan.load(file.path, display_path) catch |err| return output.failRead(display_path, err);
        const source = planned.current();
        var context: Adapter.Context = .{ .format = format };
        const root = adapter.parser.?(output.allocator, source, &context) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidSyntax => return planning.fail(output, error.InvalidSyntax, display_path, "adapter '{s}': {s}", .{ adapter.name, context.message() }),
        };
        selected.* = .{ .path = file.path, .display_path = display_path, .source = source, .root = root };
    }
    return .{ .output = output, .selector = options.files, .adapter = adapter, .format = format, .files = files };
}

/// The existing files matching `options.files` and none of `options.exclude`, sorted by
/// path, written as an app writes them (`~/...` under the home directory), so they can be passed
/// to any other call. Nothing is read. Matching no file is `error.NoFile`, which skips the
/// app with a warning naming the glob, as its program is not installed or has not run yet.
pub fn find(output: *Output, options: FindOptions) Error![]const []const u8 {
    const found = try output.expand(options.files, options.exclude);
    if (found.len == 0) return planning.failNoFile(output, options.files, "matches no file", .{});
    const paths = try output.allocator.alloc([]const u8, found.len);
    for (found, paths) |file, *path| path.* = try output.displayPath(file.path);
    return paths;
}

/// The files `files` picks, leaving out `exclude`.
fn expand(output: *Output, files: []const u8, exclude: []const []const u8) Error![]const glob.Found {
    const pattern = try output.resolvePath(files);
    const resolved_exclude = try output.allocator.alloc([]const u8, exclude.len);
    for (exclude, resolved_exclude) |written, *resolved| resolved.* = try output.resolvePath(written);
    var failure: glob.Failure = .{};
    return glob.expand(output.allocator, output.plan.io, pattern, resolved_exclude, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => return planning.fail(output, error.ReadFailed, files, "cannot read {s}: {s}", .{ failure.path, failure.reason }),
    };
}

/// `path` with the home directory written as `~`, as messages and diffs show files.
fn displayPath(output: *Output, path: []const u8) Error![]const u8 {
    const inside_home = std.mem.startsWith(u8, path, output.home) and path.len > output.home.len and path[output.home.len] == '/';
    if (!inside_home) return path;
    return std.mem.concat(output.allocator, u8, &.{ "~", path[output.home.len..] });
}

/// `values` as text through `adapter`'s serialize, in `own` format layered over the adapter's.
fn serialize(output: *Output, file: []const u8, adapter: Adapter, own: Format, values: anytype) Error![]const u8 {
    const format = try output.checkFormat(file, own.orElse(adapter.default_format).resolve());
    var context: Adapter.Context = .{ .format = format };
    const root = value.from(output.allocator, values) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.IntegerTooLarge => return planning.fail(output, error.UnsupportedValue, file, "an integer is too large for a file value", .{}),
        error.NullInList => return planning.fail(output, error.UnsupportedValue, file, "a list contains null", .{}),
    };
    var content: std.Io.Writer.Allocating = .init(output.allocator);
    errdefer content.deinit();
    adapter.serialize.?(&content.writer, root, &context) catch |err| switch (err) {
        // An allocating writer fails only when it runs out of memory.
        error.WriteFailed => return error.OutOfMemory,
        error.UnsupportedValue => return planning.fail(output, error.UnsupportedValue, file, "adapter '{s}': {s}", .{ adapter.name, context.message() }),
    };
    return content.toOwnedSlice();
}

/// Writes a whole file from a template whose placeholders resolve against `app`'s fields.
/// `options` is `.{ .file = "~/...", .text = @embedFile("templates/x"), .format = self.format }`;
/// `.text` must be comptime, so unknown paths are compile errors. `.format` (a `kosm.Format`)
/// is optional; fields left null take those of the adapter claiming the file's extension.
pub fn template(output: *Output, app: anytype, options: anytype) Error!void {
    const Options = @TypeOf(options);
    comptime checkTemplateOptions(Options);
    const path = try output.resolvePath(options.file);
    const format = try output.checkFormat(options.file, try output.templateFormat(options));

    var content: std.Io.Writer.Allocating = .init(output.allocator);
    defer content.deinit();
    var failure: template_writer.Failure = .{};
    const name = comptime if (isComptimeField(Options, "file")) options.file else "template";
    template_writer.render(&content.writer, name, options.text, app, format, &failure) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.MissingValue => return planning.fail(output, error.MissingValue, options.file, "template line {d}: kosm.{s} is null", .{ failure.line, failure.path }),
        // checkFormat already wrote this color format once.
        error.InvalidColorFormat => unreachable,
    };
    try output.addFile(options.file, path, content.written());
}

fn checkTemplateOptions(comptime Options: type) void {
    if (@typeInfo(Options) != .@"struct") @compileError("output.template: options must be a struct literal: .{ .file = ..., .text = ... }");
    for (std.meta.fieldNames(Options)) |field_name| {
        const known = std.mem.eql(u8, field_name, "file") or std.mem.eql(u8, field_name, "text") or std.mem.eql(u8, field_name, "format");
        if (!known) @compileError("output.template: unknown option '" ++ field_name ++ "'; options are file, text, format");
    }
    if (@hasField(Options, "format") and @FieldType(Options, "format") != Format)
        @compileError("output.template: .format must be a kosm.Format, e.g. self.format");
    if (!@hasField(Options, "file")) @compileError("output.template: missing option .file");
    if (!@hasField(Options, "text")) @compileError("output.template: missing option .text");
    if (!isComptimeField(Options, "text")) @compileError("output.template: .text must be comptime, e.g. @embedFile(\"templates/theme.lua\")");
}

fn checkTemplateBlockOptions(comptime Options: type) void {
    if (@typeInfo(Options) != .@"struct") @compileError("output.templateBlock: options must be a struct literal: .{ .file = ..., .id = ..., .text = ... }");
    for (std.meta.fieldNames(Options)) |field_name| {
        const known = for ([_][]const u8{ "file", "id", "text", "lang", "format", "missing" }) |option| {
            if (std.mem.eql(u8, field_name, option)) break true;
        } else false;
        if (!known) @compileError("output.templateBlock: unknown option '" ++ field_name ++ "'; options are file, id, text, lang, format, missing");
    }
    if (@hasField(Options, "format") and @FieldType(Options, "format") != Format)
        @compileError("output.templateBlock: .format must be a kosm.Format, e.g. self.format");
    inline for (.{ "file", "id", "text" }) |required| {
        if (!@hasField(Options, required)) @compileError("output.templateBlock: missing option ." ++ required);
    }
    if (!isComptimeField(Options, "text")) @compileError("output.templateBlock: .text must be comptime, e.g. @embedFile(\"templates/block.lua\")");
}

fn isComptimeField(comptime Options: type, comptime name: []const u8) bool {
    const info = @typeInfo(Options).@"struct";
    for (info.field_names, info.field_attrs) |field_name, attributes| {
        if (std.mem.eql(u8, field_name, name)) return attributes.@"comptime";
    }
    return false;
}

/// The template's own format, its null fields from the one adapter claiming its extension,
/// then kosm's.
fn templateFormat(output: *Output, options: anytype) Error!Format.Resolved {
    const own: Format = if (@hasField(@TypeOf(options), "format")) options.format else .{};
    if (own.isComplete()) return own.resolve();
    const extension = std.Io.Dir.path.extension(options.file);
    var found: ?Adapter = null;
    for (output.adapters) |adapter| {
        if (!adapter.claims(extension)) continue;
        try output.checkUnclashed(options.file, adapter.name);
        if (found) |first| return planning.fail(output, error.AmbiguousLanguage, options.file, "adapters '{s}' and '{s}' both handle '{s}' files; set every field of .format", .{ first.name, adapter.name, extension });
        found = adapter;
    }
    if (found) |adapter| return own.orElse(adapter.default_format).resolve();
    return own.resolve();
}

fn resolvePath(output: *Output, file: []const u8) Error![]const u8 {
    if (std.mem.startsWith(u8, file, "~/")) return std.Io.Dir.path.join(output.allocator, &.{ output.home, file[2..] });
    if (std.Io.Dir.path.isAbsolute(file)) return file;
    const places = output.places orelse return planning.fail(output, error.InvalidPath, file, "file paths start with ~/ or /", .{});
    return places.resolve(output.allocator, file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownPlace => return planning.fail(output, error.InvalidPath, file, "{s}", .{try places.unknownPlaceMessage(output.allocator, file)}),
    };
}

/// The adapter named `lang`, or the one claiming the file's extension.
fn findAdapter(output: *Output, file: []const u8, lang: ?[]const u8) Error!Adapter {
    if (lang) |name| {
        try output.checkUnclashed(file, name);
        for (output.adapters) |adapter| {
            if (std.mem.eql(u8, adapter.name, name)) return adapter;
        }
        return planning.fail(output, error.UnknownLanguage, file, "no adapter is named '{s}'", .{name});
    }
    const extension = std.Io.Dir.path.extension(file);
    var found: ?Adapter = null;
    for (output.adapters) |adapter| {
        if (!adapter.claims(extension)) continue;
        try output.checkUnclashed(file, adapter.name);
        if (found) |first| return planning.fail(output, error.AmbiguousLanguage, file, "adapters '{s}' and '{s}' both handle '{s}' files; pass .lang", .{ first.name, adapter.name, extension });
        found = adapter;
    }
    return found orelse planning.fail(output, error.UnknownLanguage, file, "no adapter handles '{s}' files; pass .lang", .{extension});
}

/// Fails when two packages export different adapters named `name`, never picking one.
fn checkUnclashed(output: *Output, file: []const u8, name: []const u8) Error!void {
    for (output.adapter_clashes) |clash| {
        if (!std.mem.eql(u8, clash.name, name)) continue;
        if (std.mem.eql(u8, clash.first_package, clash.second_package)) {
            return planning.fail(output, error.AmbiguousLanguage, file, "package '{s}' exports two different adapters named '{s}'", .{ clash.first_package, name });
        }
        return planning.fail(output, error.AmbiguousLanguage, file, "packages '{s}' and '{s}' both export an adapter named '{s}'; remove one of them", .{ clash.first_package, clash.second_package, name });
    }
}

/// A hand-built color format whose template does not match its components, or a float
/// precision past `Format.max_float_precision`, is caught here, once.
fn checkFormat(output: *Output, file: []const u8, format: Format.Resolved) Error!Format.Resolved {
    if (format.float_precision > Format.max_float_precision)
        return planning.fail(output, error.InvalidFormat, file, "float_precision {d} is more than the {d} decimals kosm can print", .{ format.float_precision, Format.max_float_precision });
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    format.writeColor(&discarding.writer, .{ .lightness = 0, .chroma = 0, .hue = 0 }) catch
        return planning.fail(output, error.InvalidFormat, file, "color format \"{s}\" does not match its {d} components", .{ format.color.template, format.color.components.len });
    return format;
}

/// Plans `content` as the whole file.
fn addFile(output: *Output, file: []const u8, path: []const u8, content: []const u8) Error!void {
    try output.checkPlanning(file);
    if (output.plan.findLink(path) != null) return output.failPlannedTwice(file, path);
    const planned = output.plan.load(path, file) catch |err| return output.failRead(file, err);
    try output.addEdit(planned, .{ .target = .whole_file, .start = 0, .end = planned.current().len, .content = content, .owner = output.app });
}

fn addEdit(output: *Output, file: *Plan.File, planned: Plan.Edit) Error!void {
    return planning.addEdit(output, file, planned);
}

fn failRead(output: *Output, file: []const u8, err: Plan.LoadError) Error {
    return planning.failRead(output, file, err);
}

const testing = std.testing;
const Color = @import("Color.zig");
const ColorFormat = @import("ColorFormat.zig");

/// `key = value` lines, a stand-in for a real adapter.
fn serializeLines(writer: *std.Io.Writer, root: value.Value, context: *Adapter.Context) Adapter.Error!void {
    for (root.table) |entry| {
        try writer.print("{s} = ", .{entry.key});
        switch (entry.value) {
            .string => |text| try writer.print("\"{s}\"", .{text}),
            .integer => |number| try writer.print("{d}", .{number}),
            .float => |number| try context.writeFloat(writer, number),
            .boolean => |boolean| try context.writeBoolean(writer, boolean),
            .color => |color| try context.writeColor(writer, color),
            else => return context.unsupported("'{s}' must be a plain value", .{entry.key}),
        }
        try writer.writeByte('\n');
    }
}

const lines_adapter: Adapter = .{
    .name = "lines",
    .extensions = &.{".lines"},
    .default_format = .{ .color = .hex8, .boolean = .yes_no },
    .serialize = serializeLines,
    .comment = .{ .line = "#" },
};
const other_lines_adapter: Adapter = .{ .name = "other", .extensions = &.{".lines"} };

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    plan: Plan,
    diagnostics: Diagnostics = .{},
    warnings: Warnings,
    home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,

    fn init(fixture: *Fixture) !void {
        fixture.* = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .plan = .init(testing.allocator, testing.io), .warnings = undefined };
        fixture.warnings = .init(fixture.arena.allocator());
    }

    fn deinit(fixture: *Fixture) void {
        fixture.plan.deinit();
        fixture.arena.deinit();
        fixture.tmp.cleanup();
    }

    fn output(fixture: *Fixture, app: []const u8, adapters: []const Adapter) !Output {
        const length = try fixture.tmp.dir.realPath(testing.io, &fixture.home_buffer);
        return .{
            .allocator = fixture.arena.allocator(),
            .home = fixture.home_buffer[0..length],
            .adapters = adapters,
            .plan = &fixture.plan,
            .diagnostics = &fixture.diagnostics,
            .warnings = &fixture.warnings,
            .app = app,
        };
    }
};

test "generate serializes through the adapter claiming the extension, under ~" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("terminal", &.{lines_adapter});
    const red = try Color.parseHex("#bf616a");
    try output.generate(.{ .file = "~/kitty/kosm.lines" }, .{ .name = "frost", .size = 12, .accent = red });
    try output.generate(.{ .file = "~/hex.lines", .format = .{ .color = .hex, .float_precision = 1 } }, .{ .accent = red, .blur = true, .opacity = 0.25 });

    const file = fixture.plan.files.items[0];
    try testing.expect(std.mem.endsWith(u8, file.path, "/kitty/kosm.lines"));
    try testing.expectEqualStrings("~/kitty/kosm.lines", file.display_path);
    try testing.expectEqualStrings("terminal", file.owner());
    try testing.expectEqual(null, file.old);
    try testing.expectEqualStrings("name = \"frost\"\nsize = 12\naccent = #bf616aff\n", file.new);
    try testing.expectEqualStrings("accent = #bf616a\nblur = yes\nopacity = 0.3\n", fixture.plan.files.items[1].new);
}

test "an adapter name two packages export fails when used, naming both" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("terminal", &.{lines_adapter});
    output.adapter_clashes = &.{.{ .name = "lines", .first_package = "kosm_lines", .second_package = "my_lines" }};

    try testing.expectError(error.AmbiguousLanguage, output.generate(.{ .file = "~/a.conf", .lang = "lines" }, .{ .size = 1 }));
    try testing.expectEqualStrings("packages 'kosm_lines' and 'my_lines' both export an adapter named 'lines'; remove one of them", fixture.diagnostics.message());
    try testing.expectEqualStrings("~/a.conf", fixture.diagnostics.file);
    try testing.expectEqualStrings("terminal", fixture.diagnostics.app);

    try testing.expectError(error.AmbiguousLanguage, output.generate(.{ .file = "~/a.lines" }, .{ .size = 1 }));
    try testing.expectError(error.AmbiguousLanguage, output.template(.{}, .{ .file = "~/a.lines", .text = "size" }));
    try testing.expectEqual(0, fixture.plan.files.items.len);

    output.adapter_clashes = &.{.{ .name = "lines", .first_package = "kosm_lines", .second_package = "kosm_lines" }};
    try testing.expectError(error.AmbiguousLanguage, output.generate(.{ .file = "~/a.lines" }, .{ .size = 1 }));
    try testing.expectEqualStrings("package 'kosm_lines' exports two different adapters named 'lines'", fixture.diagnostics.message());
}

test "an adapter name clash nobody uses is no error" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("terminal", &.{lines_adapter});
    output.adapter_clashes = &.{.{ .name = "css", .first_package = "kosm_css", .second_package = "my_css" }};
    try output.generate(.{ .file = "~/a.lines" }, .{ .size = 1 });
    try testing.expectEqual(1, fixture.plan.files.items.len);
}

test "generate errors name the problem and the file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("terminal", &.{ lines_adapter, other_lines_adapter });

    try testing.expectError(error.AmbiguousLanguage, output.generate(.{ .file = "~/a.lines" }, .{ .size = 1 }));
    try testing.expectEqualStrings("adapters 'lines' and 'other' both handle '.lines' files; pass .lang", fixture.diagnostics.message());
    try testing.expectEqualStrings("~/a.lines", fixture.diagnostics.file);
    try testing.expectEqualStrings("terminal", fixture.diagnostics.app);

    try testing.expectError(error.MissingCapability, output.generate(.{ .file = "~/a.lines", .lang = "other" }, .{ .size = 1 }));
    try testing.expectError(error.UnknownLanguage, output.generate(.{ .file = "~/a.toml" }, .{ .size = 1 }));
    try testing.expectError(error.InvalidPath, output.generate(.{ .file = "relative.lines", .lang = "lines" }, .{ .size = 1 }));

    try testing.expectError(error.UnsupportedValue, output.generate(.{ .file = "~/a.lines", .lang = "lines" }, .{ .sizes = .{ 1, 2 } }));
    try testing.expectEqualStrings("adapter 'lines': 'sizes' must be a plain value", fixture.diagnostics.message());

    const broken: ColorFormat = .{ .template = "{} {}", .components = &.{.hex} };
    try testing.expectError(error.InvalidFormat, output.generate(.{ .file = "~/a.lines", .lang = "lines", .format = .{ .color = broken } }, .{ .size = 1 }));
    try testing.expectError(error.InvalidFormat, output.generate(.{ .file = "~/a.lines", .lang = "lines", .format = .{ .float_precision = 13 } }, .{ .size = 1 }));
    try testing.expectEqualStrings("float_precision 13 is more than the 12 decimals kosm can print", fixture.diagnostics.message());
    try testing.expectEqual(0, fixture.plan.files.items.len);
}

test "a file path starts from the project's root, the applied kosmos' folder or a package's with ~~, and relative ones from the kosmos' folder" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("site", &.{lines_adapter});
    output.places = .{ .home = output.home, .config = "/site", .kosmos = "/site/kosm", .folders = &.{.{ .name = "krystallos", .path = "/cache/krystallos" }} };
    for ([_][]const u8{ "/site/src/a.lines", "/site/kosm/b.lines", "/site/kosm/c.lines", "/cache/krystallos/d.lines" }, [_][]const u8{ "~~/src/a.lines", "~~kosmos/b.lines", "c.lines", "~~krystallos/d.lines" }) |expected, file| {
        try testing.expectEqualStrings(expected, try output.resolvePath(file));
    }
    try testing.expectError(error.InvalidPath, output.generate(.{ .file = "~~nord/a.lines" }, .{ .size = 1 }));
    try testing.expectEqualStrings("~~nord/ names no folder kosm knows: use ~/ (home), ~~/ (the config, or the project's root), ~~kosmos/ (the applied kosmos' folder) or ~~<name>/ (a package's or local module's folder: krystallos)", fixture.diagnostics.message());
    try testing.expectEqualStrings("~~nord/a.lines", fixture.diagnostics.file);
}

test "an app's own failure names the app and its file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("hyprland", &.{lines_adapter});
    try testing.expectEqual(error.AppFailed, output.fail("~/hypr/kosm.lua", "option '{s}': a gradient needs at least one color", .{"general.col.active_border"}));
    try testing.expectEqualStrings("option 'general.col.active_border': a gradient needs at least one color", fixture.diagnostics.message());
    try testing.expectEqualStrings("~/hypr/kosm.lua", fixture.diagnostics.file);
    try testing.expectEqualStrings("hyprland", fixture.diagnostics.app);
}

test "namedFile fills {name} with kosm when shared and the kosmos' name per kosmos" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("kde", &.{lines_adapter});
    output.kosmos = "krystallos.dark";
    try testing.expectEqualStrings("~/schemes/kosm.colors", try output.namedFile("~/schemes/{name}.colors", .shared));
    try testing.expectEqualStrings("~/schemes/krystallos.dark.colors", try output.namedFile("~/schemes/{name}.colors", .per_kosmos));
    try testing.expectEqualStrings("~/schemes/mine.colors", try output.namedFile("~/schemes/mine.colors", .per_kosmos));
}

test "displayName prefers the theme's name and falls back to the kosmos' name" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("kde", &.{lines_adapter});
    output.kosmos = "krystallos";
    try testing.expectEqualStrings("Krystallos", try output.displayName("~/a.lines", "Krystallos"));
    try testing.expectEqualStrings("krystallos", try output.displayName("~/a.lines", null));
}

test "a name that needs the kosmos fails when kosm gave none, and shared files never need it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("kde", &.{lines_adapter});
    try testing.expectEqualStrings("~/kosm.colors", try output.namedFile("~/{name}.colors", .shared));
    try testing.expectError(error.NoKosmosName, output.namedFile("~/{name}.colors", .per_kosmos));
    try testing.expectEqualStrings("~/{name}.colors", fixture.diagnostics.file);
    try testing.expectError(error.NoKosmosName, output.displayName("~/a.lines", null));
}

test "two apps writing one file is an error naming the first" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var first = try fixture.output("terminal", &.{lines_adapter});
    try first.generate(.{ .file = "~/shared.lines" }, .{ .size = 1 });
    var second = try fixture.output("browser", &.{lines_adapter});
    try testing.expectError(error.EditsOverlap, second.generate(.{ .file = "~/shared.lines" }, .{ .size = 2 }));
    try testing.expectEqualStrings("browser", fixture.diagnostics.app);
    try testing.expectEqualStrings("app 'terminal' writes this whole file; two apps cannot write the same bytes", fixture.diagnostics.message());
    // The runner prints the failure after freeing the plan.
    fixture.plan.deinit();
    fixture.plan = .init(testing.allocator, testing.io);
    try testing.expectEqualStrings("~/shared.lines", fixture.diagnostics.file);
}

test "generate reads the current contents so unchanged files are left alone" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "same.lines", .data = "size = 1\n" });
    var output = try fixture.output("terminal", &.{lines_adapter});
    try output.generate(.{ .file = "~/same.lines" }, .{ .size = 1 });
    try testing.expectEqualStrings("size = 1\n", fixture.plan.files.items[0].old.?);
    try testing.expect(!fixture.plan.hasChanges());
}

const TemplateApp = struct {
    rounding: u8 = 10,
    accent: Color,
    border_inactive: ?Color = null,
    blur: bool = true,
    format: Format = .{ .color = .hex8 },
};

test "template renders the app's fields with the file's format" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("editor", &.{lines_adapter});
    const app: TemplateApp = .{ .accent = try Color.parseHex("#5e81ac") };

    try output.template(app, .{ .file = "~/theme.lua", .text = "accent = 'kosm.accent' -- {kosm.rounding}px\n", .format = app.format });
    try testing.expectEqualStrings("accent = '#5e81acff' -- 10px\n", fixture.plan.files.items[0].new);

    try output.template(app, .{ .file = "~/theme.txt", .text = "kosm.accent kosm.blur" });
    try testing.expectEqualStrings("#5e81ac true", fixture.plan.files.items[1].new);

    try output.template(app, .{ .file = "~/theme.lines", .text = "kosm.accent kosm.blur" });
    try testing.expectEqualStrings("#5e81acff yes", fixture.plan.files.items[2].new);

    try output.template(app, .{ .file = "~/more.lines", .text = "kosm.accent kosm.blur", .format = Format{ .boolean = .one_zero } });
    try testing.expectEqualStrings("#5e81acff 1", fixture.plan.files.items[3].new);
}

const vivid_green: Color = .{ .lightness = 0.9, .chroma = 0.4, .hue = 140 };

test "a color outside sRGB is written clipped, without a warning" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("terminal", &.{lines_adapter});
    try output.generate(.{ .file = "~/a.lines" }, .{ .accent = vivid_green, .glow = vivid_green.format("rgba({})", &.{.hex8}) });
    try testing.expectEqualStrings("accent = #00ff00ff\nglow = \"rgba(00ff00ff)\"\n", readPlanned(&fixture, 0));
    const app: TemplateApp = .{ .accent = vivid_green };
    try output.template(app, .{ .file = "~/theme.lua", .text = "kosm.accent.green_255\n" });
    try testing.expectEqualStrings("255\n", readPlanned(&fixture, 1));
    try testing.expectEqual(0, fixture.warnings.items.items.len);
}

test "an app's own warning names it and its file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("bar.waybar", &.{});
    try output.warn("~/.config/waybar/style.css", "font '{s}' is not installed", .{"Iosevka"});
    const warning = fixture.warnings.items.items[0];
    try testing.expectEqualStrings("bar.waybar", warning.app);
    try testing.expectEqualStrings("~/.config/waybar/style.css", warning.file);
    try testing.expectEqualStrings("font 'Iosevka' is not installed", warning.message);
}

test "template reports a null placeholder with its line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("editor", &.{});
    const app: TemplateApp = .{ .accent = try Color.parseHex("#5e81ac") };
    try testing.expectError(error.MissingValue, output.template(app, .{ .file = "~/theme.lua", .text = "a\nkosm.border_inactive\n" }));
    try testing.expectEqualStrings("template line 2: kosm.border_inactive is null", fixture.diagnostics.message());
}

fn readPlanned(fixture: *Fixture, index: usize) []const u8 {
    return fixture.plan.files.items[index].new;
}

test "block creates a missing file, or appends to one lacking the block" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "kitty.lines", .data = "font = 12" });
    var output = try fixture.output("terminal", &.{lines_adapter});

    try output.block(.{ .file = "~/new.lines", .id = "colors" }, .{ .size = 1 });
    try testing.expectEqualStrings("# kosm:begin colors\nsize = 1\n# kosm:end\n", readPlanned(&fixture, 0));
    try testing.expectEqual(null, fixture.plan.files.items[0].old);

    try output.block(.{ .file = "~/kitty.lines", .id = "colors" }, .{ .size = 1 });
    try output.block(.{ .file = "~/kitty.lines", .id = "tabs" }, .{ .size = 2 });
    try testing.expectEqualStrings("font = 12\n# kosm:begin colors\nsize = 1\n# kosm:end\n# kosm:begin tabs\nsize = 2\n# kosm:end\n", readPlanned(&fixture, 1));
}

test "find lists matching files under ~ in path order, and errors naming a glob matching none" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "zen/b.work/prefs.js", "zen/a.default/prefs.js", "zen/Crash Reports/x", "zen/c.old/prefs.js" }) |path| {
        try fixture.tmp.dir.createDirPath(testing.io, std.Io.Dir.path.dirname(path).?);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
    }
    var output = try fixture.output("zen", &.{});

    const found = try output.find(.{ .files = "~/zen/*/prefs.js", .exclude = &.{"~/zen/c.old/**"} });
    try testing.expectEqual(2, found.len);
    try testing.expectEqualStrings("~/zen/a.default/prefs.js", found[0]);
    try testing.expectEqualStrings("~/zen/b.work/prefs.js", found[1]);

    try testing.expectError(error.NoFile, output.find(.{ .files = "~/firefox/*/prefs.js" }));
    try testing.expectEqualStrings("~/firefox/*/prefs.js", fixture.diagnostics.file);
    try testing.expect(fixture.diagnostics.matched_no_file);
}

test "block replaces only the bytes between its markers" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const before = "font = 12\n  # kosm:begin colors \nsize = 9\nold = 1\n# kosm:end\n# user notes\n";
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "kitty.lines", .data = before });
    var output = try fixture.output("terminal", &.{lines_adapter});
    try output.block(.{ .file = "~/kitty.lines", .id = "colors", .format = .{ .boolean = .true_false } }, .{ .blur = true });
    try testing.expectEqualStrings("font = 12\n  # kosm:begin colors \nblur = true\n# kosm:end\n# user notes\n", readPlanned(&fixture, 0));
}

test "an unchanged block leaves its file unchanged" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "same.lines", .data = "a\n# kosm:begin colors\nsize = 1\n# kosm:end\nb\n" });
    var output = try fixture.output("terminal", &.{lines_adapter});
    try output.block(.{ .file = "~/same.lines", .id = "colors" }, .{ .size = 1 });
    try testing.expect(!fixture.plan.hasChanges());
}

test "two apps may write different blocks of one file, never the same bytes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var terminal = try fixture.output("terminal", &.{lines_adapter});
    var browser = try fixture.output("browser", &.{lines_adapter});
    try terminal.block(.{ .file = "~/shared.lines", .id = "colors" }, .{ .size = 1 });
    try browser.block(.{ .file = "~/shared.lines", .id = "tabs" }, .{ .size = 2 });
    try testing.expectEqual(1, fixture.plan.files.items.len);

    try testing.expectError(error.EditsOverlap, browser.block(.{ .file = "~/shared.lines", .id = "colors" }, .{ .size = 3 }));
    try testing.expectEqualStrings("app 'terminal' writes block 'colors' of this file; two apps cannot write the same bytes", fixture.diagnostics.message());
    try testing.expectError(error.EditsOverlap, browser.generate(.{ .file = "~/shared.lines" }, .{ .size = 3 }));

    try terminal.generate(.{ .file = "~/whole.lines" }, .{ .size = 1 });
    try testing.expectError(error.EditsOverlap, browser.block(.{ .file = "~/whole.lines", .id = "colors" }, .{ .size = 3 }));
    try testing.expectEqualStrings("app 'terminal' writes this whole file; two apps cannot write the same bytes", fixture.diagnostics.message());
}

test "block errors name the line, the id or the missing capability" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "broken.lines", .data = "a\n# kosm:begin colors\nb\n" });
    var output = try fixture.output("terminal", &.{lines_adapter});

    try testing.expectError(error.InvalidBlock, output.block(.{ .file = "~/broken.lines", .id = "tabs" }, .{ .size = 1 }));
    try testing.expectEqualStrings("line 2: kosm:begin has no kosm:end after it", fixture.diagnostics.message());
    try testing.expectEqualStrings("~/broken.lines", fixture.diagnostics.file);

    try testing.expectError(error.InvalidBlock, output.block(.{ .file = "~/a.lines", .id = "two words" }, .{ .size = 1 }));
    try testing.expectError(error.InvalidBlock, output.block(.{ .file = "~/a.lines", .id = "colors" }, .{ .note = "x\n# kosm:end" }));
    try testing.expectEqualStrings("block 'colors', line 2 of its content: the block's own content contains a kosm: marker line", fixture.diagnostics.message());

    var css_like = try fixture.output("terminal", &.{.{ .name = "plain", .extensions = &.{".plain"}, .serialize = serializeLines }});
    try testing.expectError(error.MissingCapability, css_like.block(.{ .file = "~/a.plain", .id = "colors" }, .{ .size = 1 }));
    try testing.expectEqualStrings("adapter 'plain' cannot write blocks (it has no comment syntax)", fixture.diagnostics.message());
    var no_serialize = try fixture.output("terminal", &.{.{ .name = "plain", .extensions = &.{".plain"}, .comment = .{ .line = "#" } }});
    try testing.expectError(error.MissingCapability, no_serialize.block(.{ .file = "~/a.plain", .id = "colors" }, .{ .size = 1 }));
    try testing.expectEqual(1, fixture.plan.files.items.len);
    try testing.expect(!fixture.plan.hasChanges());
}

test "templateBlock appends a template's lines to an existing file, and leaves them alone afterwards" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "main.lines", .data = "font = 12" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "done.lines", .data = "a\n# kosm:begin include\nload #5e81acff\n# kosm:end\nb\n" });
    var output = try fixture.output("terminal", &.{lines_adapter});
    const app: TemplateApp = .{ .accent = try Color.parseHex("#5e81ac") };

    try output.templateBlock(app, .{ .file = "~/main.lines", .id = "include", .text = "load kosm.accent\n", .missing = .skip });
    try testing.expectEqualStrings("font = 12\n# kosm:begin include\nload #5e81acff\n# kosm:end\n", readPlanned(&fixture, 0));
    try output.templateBlock(app, .{ .file = "~/done.lines", .id = "include", .text = "load kosm.accent", .missing = .skip });
    try testing.expect(!fixture.plan.files.items[1].changed());
    try output.templateBlock(app, .{ .file = "~/new.txt", .id = "include", .text = "load kosm.accent", .lang = "lines", .format = Format{ .color = .hex } });
    try testing.expectEqualStrings("# kosm:begin include\nload #5e81ac\n# kosm:end\n", readPlanned(&fixture, 2));
    try testing.expectEqual(0, fixture.warnings.items.items.len);
}

test "a block skipping a missing file plans nothing and warns with its lines" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("hyprland", &.{lines_adapter});
    const app: TemplateApp = .{ .accent = try Color.parseHex("#5e81ac") };

    try output.templateBlock(app, .{ .file = "~/hypr/main.lines", .id = "include", .text = "load kosm\n", .missing = .skip });
    try output.block(.{ .file = "~/other.lines", .id = "colors", .missing = .skip }, .{ .size = 1 });
    try testing.expectEqual(0, fixture.plan.files.items.len);
    const warnings = fixture.warnings.items.items;
    try testing.expectEqual(2, warnings.len);
    try testing.expectEqualStrings("~/hypr/main.lines", warnings[0].file);
    try testing.expectEqualStrings("does not exist, so block 'include' is not written; apply again once it exists, or add the block's lines yourself:\nload kosm", warnings[0].message);

    var terminal = try fixture.output("terminal", &.{lines_adapter});
    try terminal.generate(.{ .file = "~/created.lines" }, .{ .size = 1 });
    try testing.expectError(error.EditsOverlap, output.block(.{ .file = "~/created.lines", .id = "colors", .missing = .skip }, .{ .size = 2 }));
}

test "templateBlock errors name the block" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("editor", &.{ lines_adapter, .{ .name = "plain", .extensions = &.{".plain"} } });
    const app: TemplateApp = .{ .accent = try Color.parseHex("#5e81ac") };
    try testing.expectError(error.MissingValue, output.templateBlock(app, .{ .file = "~/a.lines", .id = "theme", .text = "a\nkosm.border_inactive\n" }));
    try testing.expectEqualStrings("block 'theme', template line 2: kosm.border_inactive is null", fixture.diagnostics.message());
    try testing.expectError(error.MissingCapability, output.templateBlock(app, .{ .file = "~/a.plain", .id = "theme", .text = "a" }));
    try testing.expectError(error.InvalidBlock, output.templateBlock(app, .{ .file = "~/a.lines", .id = "two words", .text = "a" }));
    try testing.expectError(error.InvalidBlock, output.templateBlock(app, .{ .file = "~/a.lines", .id = "theme", .text = "# kosm:end\n" }));
    try testing.expectEqual(0, fixture.plan.files.items.len);
}

test "the value forms write a table built at run time like the typed ones" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("visualizer", &.{lines_adapter});
    const accent = try Color.parseHex("#5e81ac");
    const values: value.Value = .{ .table = &.{ .{ .key = "bars", .value = .{ .integer = 4 } }, .{ .key = "accent", .value = .{ .color = accent } } } };
    try output.generateValue(.{ .file = "~/a.lines" }, values);
    try output.blockValue(.{ .file = "~/b.lines", .id = "colors" }, values);
    try output.templateValue(.{ .file = "~/c.lines", .text = "bars kosm.bars, {kosm.accent}\n" }, values);
    try output.templateBlockValue(.{ .file = "~/d.lines", .id = "colors", .text = "kosm.accent.hex" }, values);
    try testing.expectEqualStrings("bars = 4\naccent = #5e81acff\n", fixture.plan.files.items[0].new);
    try testing.expectEqualStrings("# kosm:begin colors\nbars = 4\naccent = #5e81acff\n# kosm:end\n", readPlanned(&fixture, 1));
    try testing.expectEqualStrings("bars 4, #5e81acff\n", fixture.plan.files.items[2].new);
    try testing.expectEqualStrings("# kosm:begin colors\n5e81ac\n# kosm:end\n", readPlanned(&fixture, 3));
}

test "a run-time template naming nothing fails naming the file, the line and the path" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("visualizer", &.{lines_adapter});
    const values: value.Value = .{ .table = &.{.{ .key = "bars", .value = .{ .integer = 4 } }} };
    try testing.expectError(error.InvalidTemplate, output.templateValue(.{ .file = "~/c.lines", .text = "a\nkosm.bar" }, values));
    try testing.expectEqualStrings("~/c.lines", fixture.diagnostics.file);
    try testing.expectEqualStrings("template line 2: kosm.bar: it names nothing; there is no field 'bar'", fixture.diagnostics.message());
    try testing.expectError(error.InvalidTemplate, output.templateBlockValue(.{ .file = "~/d.lines", .id = "colors", .text = "{kosm.bars" }, values));
    try testing.expectEqualStrings("block 'colors', template line 1: '{' before 'kosm.' is never closed with '}'", fixture.diagnostics.message());
    try testing.expectEqual(0, fixture.plan.files.items.len);
}

test "tree lists files and links below a folder in path order, without following links" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "theme/apps/scalable");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "theme/index.theme", .data = "[Icon Theme]\n" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "theme/apps/scalable/b.svg", .data = "<svg/>" });
    try fixture.tmp.dir.symLink(testing.io, "b.svg", "theme/apps/scalable/a.svg", .{});
    try fixture.tmp.dir.symLink(testing.io, "apps", "theme/linked", .{});
    var output = try fixture.output("icons", &.{});

    const entries = try output.tree("~/theme");
    try testing.expectEqual(4, entries.len);
    try testing.expectEqualStrings("apps/scalable/a.svg", entries[0].path);
    try testing.expectEqualStrings("b.svg", entries[0].target.?);
    try testing.expectEqualStrings("apps/scalable/b.svg", entries[1].path);
    try testing.expectEqual(null, entries[1].target);
    try testing.expectEqualStrings("index.theme", entries[2].path);
    try testing.expectEqualStrings("linked", entries[3].path);
    try testing.expectEqualStrings("apps", entries[3].target.?);
    try testing.expectEqualStrings("<svg/>", try output.read("~/theme/apps/scalable/a.svg"));

    try testing.expectError(error.ReadFailed, output.tree("~/missing"));
    try testing.expectEqualStrings("~/missing", fixture.diagnostics.file);
    try testing.expectError(error.ReadFailed, output.read("~/theme/missing.svg"));
    try testing.expectEqualStrings("cannot read it: FileNotFound", fixture.diagnostics.message());
}

test "link plans a link, and a path written twice as link or file names the first app" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "taken.svg", .data = "<svg/>" });
    var output = try fixture.output("icons", &.{});

    try output.link(.{ .file = "~/icons/a.svg", .target = "b.svg", .group = "~/icons" });
    try testing.expectEqualStrings("~/icons", fixture.plan.links.items[0].group.?);
    try testing.expectError(error.EditsOverlap, output.verbatim(.{ .file = "~/icons/a.svg", .content = "" }));
    try testing.expectEqualStrings("app 'icons' makes this path a link; two apps cannot write the same path", fixture.diagnostics.message());
    try output.verbatim(.{ .file = "~/icons/b.svg", .content = "<svg/>", .group = "~/icons" });
    try testing.expectEqualStrings("~/icons", fixture.plan.files.items[0].group.?);
    try testing.expectError(error.EditsOverlap, output.link(.{ .file = "~/icons/b.svg", .target = "a.svg" }));
    try testing.expectEqualStrings("app 'icons' writes this file; two apps cannot write the same path", fixture.diagnostics.message());
    try testing.expectError(error.NotALink, output.link(.{ .file = "~/taken.svg", .target = "a.svg" }));
    try testing.expectEqualStrings("~/taken.svg", fixture.diagnostics.file);
}

test "verbatimAll and linkAll plan what verbatim and link would, in order" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "icons");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "icons/same.svg", .data = "<svg/>" });
    try fixture.tmp.dir.symLink(testing.io, "old.svg", "icons/moved.svg", .{});
    var output = try fixture.output("icons", &.{});

    var files: [40]VerbatimOptions = undefined;
    for (&files, 0..) |*options, index| options.* = .{ .file = try std.fmt.allocPrint(output.allocator, "~/icons/{d}.svg", .{index}), .content = "<new/>", .group = "~/icons" };
    files[0] = .{ .file = "~/icons/same.svg", .content = "<svg/>", .executable = true, .group = "~/icons" };
    try output.verbatimAll(&files);
    try testing.expectEqual(files.len, fixture.plan.files.items.len);
    for (files, fixture.plan.files.items) |options, planned| try testing.expectEqualStrings(options.file, planned.display_path);
    try testing.expectEqualStrings("<svg/>", fixture.plan.files.items[0].old.?);
    try testing.expect(fixture.plan.files.items[0].executable);
    try testing.expectEqual(null, fixture.plan.files.items[1].old);
    try testing.expectEqualStrings("~/icons", fixture.plan.files.items[1].group.?);

    try output.linkAll(&.{
        .{ .file = "~/icons/moved.svg", .target = "new.svg", .group = "~/icons" },
        .{ .file = "~/icons/fresh.svg", .target = "new.svg" },
    });
    try testing.expectEqualStrings("old.svg", fixture.plan.links.items[0].old_target.?);
    try testing.expectEqualStrings("~/icons", fixture.plan.links.items[0].group.?);
    try testing.expectEqual(null, fixture.plan.links.items[1].old_target);
}

test "verbatimAll and linkAll fail on the first path in order that clashes, naming it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "taken.svg", .data = "<svg/>" });
    var output = try fixture.output("icons", &.{});
    try output.link(.{ .file = "~/linked.svg", .target = "a.svg" });

    try testing.expectError(error.EditsOverlap, output.verbatimAll(&.{
        .{ .file = "~/a.svg", .content = "" },
        .{ .file = "~/linked.svg", .content = "" },
        .{ .file = "~/b.svg", .content = "" },
    }));
    try testing.expectEqualStrings("~/linked.svg", fixture.diagnostics.file);
    try testing.expectError(error.NotALink, output.linkAll(&.{
        .{ .file = "~/c.svg", .target = "a.svg" },
        .{ .file = "~/taken.svg", .target = "a.svg" },
        .{ .file = "~/linked.svg", .target = "a.svg" },
    }));
    try testing.expectEqualStrings("~/taken.svg", fixture.diagnostics.file);
}

/// Squares numbers in `parallel`, failing on and warning about the ones it is told to.
const Squaring = struct {
    fail_on: []const u64 = &.{},
    warn_on: []const u64 = &.{},

    const Item = struct { number: u64, square: u64 = 0 };

    fn work(squaring: Squaring, output: *Output, item: *Item) Error!void {
        const file = try std.fmt.allocPrint(output.allocator, "~/{d}", .{item.number});
        if (std.mem.findScalar(u64, squaring.warn_on, item.number) != null) try output.warn(file, "warned", .{});
        if (std.mem.findScalar(u64, squaring.fail_on, item.number) != null) return output.fail(file, "failed on {d}", .{item.number});
        item.square = item.number * item.number;
    }

    fn plan(_: Squaring, output: *Output, _: *Item) Error!void {
        try output.verbatim(.{ .file = "~/planned", .content = "" });
    }
};

fn testSquares(allocator: std.mem.Allocator) ![]Squaring.Item {
    const items = try allocator.alloc(Squaring.Item, 500);
    for (items, 0..) |*item, index| item.* = .{ .number = index };
    return items;
}

test "parallel runs work on every item, and keeps warnings in the items' order" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("icons", &.{});
    const items = try testSquares(output.allocator);
    try output.parallel(Squaring.Item, items, Squaring{ .warn_on = &.{ 400, 3, 77 } }, Squaring.work);
    for (items) |item| try testing.expectEqual(item.number * item.number, item.square);
    try testing.expectEqual(3, fixture.warnings.items.items.len);
    for (fixture.warnings.items.items, [_][]const u8{ "~/3", "~/77", "~/400" }) |warning, file| {
        try testing.expectEqualStrings(file, warning.file);
        try testing.expectEqualStrings("icons", warning.app);
    }
}

test "parallel fails as the first failing item in order would, with its message" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("icons", &.{});
    for (0..20) |_| {
        const items = try testSquares(output.allocator);
        try testing.expectError(error.AppFailed, output.parallel(Squaring.Item, items, Squaring{ .fail_on = &.{ 490, 250, 251 }, .warn_on = &.{ 10, 260 } }, Squaring.work));
        try testing.expectEqualStrings("failed on 250", fixture.diagnostics.message());
        try testing.expectEqualStrings("~/250", fixture.diagnostics.file);
        try testing.expectEqualStrings("icons", fixture.diagnostics.app);
        try testing.expectEqualStrings("~/10", fixture.warnings.items.items[fixture.warnings.items.items.len - 1].file);
    }
}

test "planning from work given to parallel fails, and plans nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var output = try fixture.output("icons", &.{});
    const items = try testSquares(output.allocator);
    try testing.expectError(error.PlannedInParallelWork, output.parallel(Squaring.Item, items, Squaring{}, Squaring.plan));
    try testing.expectEqualStrings("~/planned", fixture.diagnostics.file);
    try testing.expectEqual(0, fixture.plan.files.items.len);
    try output.parallel(Squaring.Item, &.{}, Squaring{}, Squaring.plan);
}
