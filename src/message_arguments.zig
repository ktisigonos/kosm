//! Format arguments made run-time values, so the messages kosm builds from names known at compile
//! time (a type's, a field's) share one formatting function per format instead of one per name:
//! a tuple holding a compile-time string is a type of its own, and each such type costs the build
//! another copy of `std.Io.Writer.print`.

const std = @import("std");

/// `arguments` as a tuple of run-time fields, strings as `[]const u8`; any other value as given.
pub fn runtime(arguments: anytype) Runtime(@TypeOf(arguments)) {
    const Given = @TypeOf(arguments);
    if (Runtime(Given) == Given) return arguments;
    var result: Runtime(Given) = undefined;
    inline for (0..@typeInfo(Given).@"struct".field_types.len) |index| result[index] = arguments[index];
    return result;
}

/// The tuple `runtime` makes of a `Given`: `Given` itself unless it is a tuple whose every field
/// can be held at run time.
pub fn Runtime(comptime Given: type) type {
    const info = switch (@typeInfo(Given)) {
        .@"struct" => |info| if (info.is_tuple) info else return Given,
        else => return Given,
    };
    var types: [info.field_types.len]type = undefined;
    for (info.field_types, &types) |Field, *widened| {
        if (isComptimeOnly(Field)) return Given;
        widened.* = if (isString(Field)) []const u8 else Field;
    }
    return @Tuple(&types);
}

/// Whether `T` points to an array of bytes, as a string literal or `@typeName` does.
fn isString(comptime T: type) bool {
    const pointer = switch (@typeInfo(T)) {
        .pointer => |pointer| pointer,
        else => return false,
    };
    if (pointer.size != .one) return false;
    return switch (@typeInfo(pointer.child)) {
        .array => |array| array.child == u8,
        else => false,
    };
}

fn isComptimeOnly(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .comptime_int, .comptime_float, .enum_literal, .type, .null, .undefined, .void, .noreturn, .@"fn" => true,
        else => false,
    };
}

const testing = std.testing;

test "compile-time strings become slices, so calls with different names share a type" {
    const first = runtime(.{ @typeName(u8), @as(usize, 1) });
    const second = runtime(.{ @typeName(std.Io.Writer), @as(usize, 2) });
    try testing.expect(@TypeOf(first) == @TypeOf(second));
    try testing.expectEqualStrings("u8", first[0]);
    try testing.expectEqualStrings("Io.Writer", second[0][second[0].len - "Io.Writer".len ..]);
    try testing.expectEqual(2, second[1]);
}

test "arguments a run-time tuple cannot hold are given unchanged" {
    const given = .{ "name", 3 };
    try testing.expect(@TypeOf(runtime(given)) == @TypeOf(given));
    const named = .{ .name = "name" };
    try testing.expect(@TypeOf(runtime(named)) == @TypeOf(named));
}
