//! What `kosm colors` prints: every theme in a kosmos' tree as the kosmos built it (a base keeps
//! the one its apps were built from), its palette and roles, each color between its dark and light
//! variations, as hex values with, on a terminal, a block in each color, and a mark on a line
//! holding colors clipped from outside sRGB.

const std = @import("std");
const kosm = @import("kosm");
const discovery = @import("discovery.zig");

/// Width of a color's block, in spaces.
const block_width = 6;
/// The names are padded to the longest one, `background`, plus a gap.
const name_width = 12;
/// The spaces before a name.
const indent = 2;
/// Width of a color's hex value, `#rrggbb`.
const hex_width = 7;
/// The spaces between a block and its hex value, and between two colors.
const gap = 2;

/// The colors of a line, in order, each written under its name.
const Shade = enum { dark, regular, light };

/// Writes every `kosm.Theme` in `tree` outside its apps, in field order, each under its path in
/// the tree, with an empty line between two. Returns how many it wrote. With `blocks`, a block
/// in each color (truecolor escapes) comes before its hex value.
pub fn writeThemes(writer: *std.Io.Writer, tree: anytype, blocks: bool) std.Io.Writer.Error!usize {
    var count: usize = 0;
    try writeNode(writer, tree, "", blocks, &count);
    return count;
}

fn writeNode(writer: *std.Io.Writer, node: anytype, comptime path: []const u8, blocks: bool, count: *usize) std.Io.Writer.Error!void {
    @setEvalBranchQuota(discovery.branch_quota);
    const Node = @TypeOf(node);
    if (@typeInfo(Node) == .optional) {
        if (node) |present| try writeNode(writer, present, path, blocks, count);
        return;
    }
    if (Node == kosm.Theme) {
        if (count.* > 0) try writer.writeByte('\n');
        count.* += 1;
        return writeTheme(writer, if (path.len == 0) "theme" else path, node, blocks);
    }
    // An app's own theme is the one it was built from, which the tree's already shows.
    if (comptime discovery.isApp(Node) or @typeInfo(Node) != .@"struct") return;
    inline for (@typeInfo(Node).@"struct".field_names) |name| {
        try writeNode(writer, @field(node, name), if (path.len == 0) name else path ++ "." ++ name, blocks, count);
    }
}

/// A line naming the theme (`base.theme: Krystallos, dark`, with its background alpha when
/// below 1), then the palette (black, white, gray and the 12 hues in wheel order) and the roles,
/// a color per line as `name  #rrggbb  #rrggbb  #rrggbb`: its `lightness.dark` variation, the
/// color itself and its `lightness.light` variation, as the theme defines them. `clipped: light`
/// ends a line whose colors named there are outside sRGB, the hex value being the nearest in it.
pub fn writeTheme(writer: *std.Io.Writer, path: []const u8, theme: kosm.Theme, blocks: bool) std.Io.Writer.Error!void {
    try writer.print("{s}: ", .{path});
    if (theme.name) |name| try writer.print("{s}, ", .{name});
    try writer.writeAll(@tagName(theme.mode));
    if (theme.background_alpha < 1) try writer.print(", background alpha {d}", .{theme.background_alpha});
    try writer.writeByte('\n');
    const lightness = theme.variations.lightness;
    try writeHeading(writer, "palette", blocks);
    inline for (@typeInfo(kosm.Palette.Resolved).@"struct".field_names) |name| {
        try writeColor(writer, name, @field(theme.palette, name), lightness, blocks);
    }
    try writeHeading(writer, "roles", blocks);
    inline for (@typeInfo(kosm.Theme.Roles).@"struct".field_names) |role| {
        try writeColor(writer, role, @field(theme.roles, role), lightness, blocks);
    }
}

/// A section's name with each shade's over its column.
fn writeHeading(writer: *std.Io.Writer, section: []const u8, blocks: bool) std.Io.Writer.Error!void {
    try writer.writeAll(section);
    try writer.splatByteAll(' ', indent + name_width - section.len);
    const block: usize = if (blocks) block_width + gap else 0;
    const column = block + hex_width + gap;
    for (std.enums.values(Shade), 1..) |shade, position| {
        const title = @tagName(shade);
        try writer.writeAll(title);
        if (position < std.enums.values(Shade).len) try writer.splatByteAll(' ', column - title.len);
    }
    try writer.writeByte('\n');
}

fn writeColor(writer: *std.Io.Writer, name: []const u8, color: kosm.Color, lightness: kosm.Variations.Lightness, blocks: bool) std.Io.Writer.Error!void {
    const shades: std.enums.EnumArray(Shade, kosm.Color) = .init(.{
        .dark = lightness.dark.apply(color),
        .regular = color,
        .light = lightness.light.apply(color),
    });
    try writer.splatByteAll(' ', indent);
    try writer.writeAll(name);
    try writer.splatByteAll(' ', name_width - name.len);
    for (shades.values, 0..) |shade, position| {
        if (position > 0) try writer.splatByteAll(' ', gap);
        try writeShade(writer, shade, blocks);
    }
    try writeClipped(writer, shades);
    try writer.writeByte('\n');
}

fn writeShade(writer: *std.Io.Writer, color: kosm.Color, blocks: bool) std.Io.Writer.Error!void {
    const hex = color.hex();
    if (blocks) {
        const digits = hex.slice()[1..];
        // The hex text always holds six digits, so parsing them cannot fail.
        const red = std.fmt.parseInt(u8, digits[0..2], 16) catch unreachable;
        const green = std.fmt.parseInt(u8, digits[2..4], 16) catch unreachable;
        const blue = std.fmt.parseInt(u8, digits[4..6], 16) catch unreachable;
        try writer.print("\x1b[48;2;{d};{d};{d}m", .{ red, green, blue });
        try writer.splatByteAll(' ', block_width);
        try writer.writeAll("\x1b[0m");
        try writer.splatByteAll(' ', gap);
    }
    try writer.writeAll(hex.slice());
}

/// Names the shades outside sRGB, if any.
fn writeClipped(writer: *std.Io.Writer, shades: std.enums.EnumArray(Shade, kosm.Color)) std.Io.Writer.Error!void {
    var first = true;
    for (std.enums.values(Shade)) |shade| {
        if (!shades.get(shade).clips(.hex)) continue;
        try writer.writeAll(if (first) "  clipped: " else ", ");
        try writer.writeAll(@tagName(shade));
        first = false;
    }
}

const testing = std.testing;

const frost_palette: kosm.Palette = .{ .black = kosm.hex("000000"), .white = kosm.hex("ffffff"), .red = kosm.hex("ff0000"), .cyan = kosm.hex("00ffff") };

/// An app holding the theme it was built from, which `writeThemes` must not show twice.
const ThemedApp = struct {
    theme: kosm.Theme,

    pub fn apply(self: ThemedApp, output: *kosm.Output) !void {
        _ = self;
        _ = output;
    }
};

const Base = struct { kitty: ?ThemedApp, theme: kosm.Theme };
const Tree = struct { base: Base, spare: ?Base, size: u32 };

fn frostTree() Tree {
    var theme: kosm.Theme = .from(.{ .palette = frost_palette, .mode = .light });
    theme.name = "Frost";
    theme.background_alpha = 0.75;
    return .{ .base = .{ .kitty = .{ .theme = theme }, .theme = theme }, .spare = null, .size = 3 };
}

fn written(tree: anytype, blocks: bool, count: usize) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer text.deinit();
    try testing.expectEqual(count, try writeThemes(&text.writer, tree, blocks));
    return text.toOwnedSlice();
}

test "the themes of a tree are found by path, outside its apps and null optionals" {
    const text = try written(frostTree(), false, 1);
    defer testing.allocator.free(text);
    try testing.expectStringStartsWith(text,
        \\base.theme: Frost, light, background alpha 0.75
        \\palette       dark     regular  light
        \\  black       #000000  #000000  #
    );
    try testing.expect(std.mem.find(u8, text, "\n  red         #") != null);
    try testing.expect(std.mem.find(u8, text, "\nroles         dark     regular  light\n  background  #") != null);
    try testing.expect(std.mem.find(u8, text, "\n  error       #") != null);
    try testing.expect(std.mem.find(u8, text, "\x1b") == null);

    var both = frostTree();
    both.spare = both.base;
    const twice = try written(both, false, 2);
    defer testing.allocator.free(twice);
    try testing.expect(std.mem.find(u8, twice, "\n\nspare.theme: Frost, light") != null);
    const none = try written(struct { size: u32 }{ .size = 1 }, false, 0);
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("", none);
}

test "each color is between its dark and light variations, as the theme defines them" {
    const teal: kosm.Color = .{ .lightness = 0.6, .chroma = 0.05, .hue = 190 };
    var theme: kosm.Theme = .from(.{ .palette = .{ .black = kosm.hex("000000"), .white = kosm.hex("ffffff"), .teal = teal }, .mode = .light });
    theme.variations.lightness.dark = .{ .lightness = -0.3 };
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try writeTheme(&text.writer, "theme", theme, false);
    var dark = teal;
    dark.lightness = 0.3;
    var light = teal;
    light.lightness = 0.7;
    var line: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&line, "\n  teal        {s}  {s}  {s}\n", .{ dark.hex().slice(), teal.hex().slice(), light.hex().slice() });
    try testing.expect(std.mem.find(u8, text.written(), expected) != null);
}

test "a dark theme without a name or alpha shows only its mode, and clipped colors are marked" {
    const vivid: kosm.Palette = .{ .black = kosm.hex("000000"), .white = kosm.hex("ffffff"), .green = .{ .lightness = 0.9, .chroma = 0.4, .hue = 140 } };
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try writeTheme(&text.writer, "theme", .from(.{ .palette = vivid, .mode = .dark }), false);
    try testing.expectStringStartsWith(text.written(), "theme: dark\npalette  ");
    const green = text.written()[std.mem.find(u8, text.written(), "\n  green  ").? + 1 ..];
    try testing.expect(std.mem.endsWith(u8, green[0..std.mem.findScalar(u8, green, '\n').?], "  clipped: dark, regular, light"));
    const gray = text.written()[std.mem.find(u8, text.written(), "\n  gray  ").? + 1 ..];
    try testing.expect(std.mem.find(u8, gray[0..std.mem.findScalar(u8, gray, '\n').?], "clipped") == null);
}

test "with blocks each color is drawn in truecolor before its hex value" {
    const text = try written(frostTree(), true, 1);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "  \x1b[48;2;255;0;0m      \x1b[0m  #ff0000  \x1b[") != null);
    try testing.expect(std.mem.find(u8, text, "palette       dark             regular          light\n  black       \x1b[48;2;0;0;0m      \x1b[0m  #000000  \x1b[") != null);
}
