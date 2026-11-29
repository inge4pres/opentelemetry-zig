const std = @import("std");
const Baggage = @import("api/baggage.zig").Baggage;

// Converts a key-value pair into a pbcommon.KeyValue.
// It only supports a subset of the possible value types available in attributes.
fn keyValue(comptime T: type) type {
    return struct {
        key: []const u8,
        value: T,

        fn resolve(self: keyValue(T)) Attribute {
            return Attribute{
                .key = self.key,
                .value = switch (@TypeOf(self.value)) {
                    bool => .{ .bool = self.value },
                    []const u8, [:0]const u8, *[:0]const u8 => .{ .string = self.value },
                    []u8, [:0]u8, *const [:0]u8 => .{ .string = self.value },
                    isize, usize, i16, i32, i64, u16, u32, u64 => .{ .int = @intCast(self.value) },
                    f32, f64 => .{ .double = @floatCast(self.value) },
                    else => @compileError("unsupported value type for attribute " ++ @typeName(@TypeOf(self.value))),
                },
            };
        }
    };
}

/// Represents a value that can be stored in an Attribute.
pub const AttributeValue = union(enum) {
    bool: bool,
    string: []const u8,
    int: i64,
    double: f64,
    /// Baggage is stored directly in Context (not as a regular attribute)
    baggage: Baggage,

    fn toString(self: AttributeValue, allocator: std.mem.Allocator) ![]const u8 {
        switch (self) {
            .bool => {
                const ret: []const u8 = if (self.bool) "0" else "1";
                return allocator.dupe(u8, ret);
            },
            .string => return allocator.dupe(u8, self.string),
            .int => return allocator.print("{d}", .{self.int}),
            .double => return allocator.print("{d}", .{self.double}),
            .baggage => return allocator.dupe(u8, "<baggage>"),
        }
    }

    fn toStringNoAlloc(self: AttributeValue) []const u8 {
        switch (self) {
            .bool => return if (self.bool) "0" else "1",
            .string => return self.string,
            .int => {
                // Thread-local buffer: safe against concurrent formatting across threads.
                const S = struct {
                    threadlocal var buf: [64]u8 = undefined;
                };
                const result = std.mem.print(&S.buf, "{d}", .{self.int}) catch unreachable;
                return S.buf[0..result.len];
            },
            .double => {
                const S = struct {
                    threadlocal var buf: [64]u8 = undefined;
                };
                const result = std.mem.print(&S.buf, "{d}", .{self.double}) catch unreachable;
                return S.buf[0..result.len];
            },
            .baggage => return "<baggage>",
        }
    }

    /// Custom JSON serialization to handle baggage case
    pub fn jsonStringify(self: AttributeValue, jws: anytype) !void {
        switch (self) {
            .bool => |v| try jws.write(v),
            .string => |v| try jws.write(v),
            .int => |v| try jws.write(v),
            .double => |v| try jws.write(v),
            .baggage => try jws.write("<baggage>"),
        }
    }
};

/// Represents a key-value pair.
pub const Attribute = struct {
    key: []const u8,
    value: AttributeValue,

    // Caller owns the memory returned by this function and shold free it.
    fn toString(self: Attribute, allocator: std.mem.Allocator) ![]const u8 {
        const value = try self.value.toString(allocator);
        defer allocator.free(value);

        return allocator.print("{s}={s}", .{ self.key, value });
    }

    pub fn dupe(allocator: std.mem.Allocator, attr: Attribute) !Attribute {
        const key = try allocator.dupe(u8, attr.key);
        errdefer allocator.free(key);

        const value = switch (attr.value) {
            .string => AttributeValue{ .string = try allocator.dupe(u8, attr.value.string) },
            .bool => AttributeValue{ .bool = attr.value.bool },
            .int => AttributeValue{ .int = attr.value.int },
            .double => AttributeValue{ .double = attr.value.double },
            .baggage => AttributeValue{ .baggage = attr.value.baggage },
        };

        return Attribute{
            .key = key,
            .value = value,
        };
    }
};

/// Compile-time builders for attribute lists, see `attributes/builders.zig`.
pub const fromPairs = @import("attributes/builders.zig").fromPairs;
pub const flatten = @import("attributes/builders.zig").flatten;

/// Creates a slice of attributes from a list of key-value pairs.
/// Caller owns the returned memory and should free the slice when done
/// through the same allocator.
pub const Attributes = struct {
    const Self = @This();
    attributes: ?[]Attribute = null,

    pub fn with(attributes: ?[]Attribute) Self {
        return Self{ .attributes = attributes };
    }
    // Allows implementing HashMaps
    pub const HashContext = struct {
        fn compareAttributes(context: void, a: Attribute, b: Attribute) bool {
            _ = context;
            return std.mem.lessThan(u8, a.key, b.key);
        }

        const MAX_ATTRS = 128;

        pub fn hash(_: HashContext, self: Attributes) u64 {
            var h = std.hash.Wyhash.init(0);
            const attrs = self.attributes orelse &[_]Attribute{};

            // Enforce soft limit: only hash up to MAX_ATTRS attributes
            const count = @min(attrs.len, MAX_ATTRS);

            var buffer: [MAX_ATTRS]Attribute = undefined;
            const to_sort = buffer[0..count];
            @memcpy(to_sort, attrs[0..count]);

            if (to_sort.len > 1) {
                std.mem.sort(Attribute, to_sort, {}, compareAttributes);
            }

            for (to_sort) |attr| {
                h.update(attr.key);
                h.update(attr.value.toStringNoAlloc());
            }
            return h.final();
        }
        pub fn eql(_: HashContext, a: Self, b: Self) bool {
            const aAttrs = a.attributes orelse &[_]Attribute{};
            const bAttrs = b.attributes orelse &[_]Attribute{};
            if (aAttrs.len != bAttrs.len) {
                return false;
            }
            var compared: usize = 0;
            for (aAttrs) |aAttr| {
                for (bAttrs) |bAttr| {
                    const same_value = if (aAttr.value == .string and bAttr.value == .string)
                        std.mem.eql(u8, aAttr.value.string, bAttr.value.string)
                    else
                        std.meta.eql(aAttr.value, bAttr.value);
                    if (std.mem.eql(u8, aAttr.key, bAttr.key) and same_value) {
                        compared += 1;
                    }
                }
            }
            return compared == aAttrs.len;
        }
    };

    // Allows implementing ArrayHashMaps
    pub const ArrayHashContext = struct {
        pub fn hash(_: ArrayHashContext, self: Attributes) u32 {
            const hc = HashContext{};
            return @truncate(hc.hash(self));
        }

        pub fn eql(_: ArrayHashContext, a: Self, b: Self, _: usize) bool {
            const hc = HashContext{};
            return hc.eql(a, b);
        }
    };
    /// Creates a slice of attributes from a list of key-value pairs.
    /// Caller owns the returned memory and should free the slice when done via the same allocator.
    pub fn from(allocator: std.mem.Allocator, keyValues: anytype) std.mem.Allocator.Error!?[]Attribute {
        // Straight copied from the zig std library: std.fmt.
        // Check if the argument is a tuple.
        const ArgsType = @TypeOf(keyValues);
        const args_type_info = @typeInfo(ArgsType);
        if (args_type_info != .@"struct") {
            @compileError("expected a tuple argument, found " ++ @typeName(ArgsType));
        }
        // Fast path: if the length is 0, return null.
        const field_names = args_type_info.@"struct".field_names;
        if (field_names.len == 0) {
            return null;
        }
        if (field_names.len % 2 != 0) {
            @compileError("expected an even number of arguments");
        }

        var attrs: []Attribute = try allocator.alloc(Attribute, field_names.len / 2);
        var key: []const u8 = undefined;
        comptime var i = 1;
        // Unroll the loop at compile time.
        inline for (field_names) |name| {
            const e = @field(keyValues, name);
            if (i % 2 == 0) {
                const keyVal = keyValue(@TypeOf(e)){ .key = key, .value = e };
                attrs[i / 2 - 1] = keyVal.resolve();
            } else {
                key = e;
            }
            i += 1;
        }
        return attrs;
    }

    /// Creates a slice of attributes from a tuple of key-value pairs using the provided buffer.
    /// Does not allocate heap memory.
    pub fn fromBuffer(buffer: []Attribute, keyValues: anytype) ?[]Attribute {
        const ArgsType = @TypeOf(keyValues);
        const args_type_info = @typeInfo(ArgsType);
        if (args_type_info != .@"struct") {
            @compileError("expected a tuple argument, found " ++ @typeName(ArgsType));
        }
        const field_names = args_type_info.@"struct".field_names;
        if (field_names.len == 0) {
            return null;
        }
        if (field_names.len % 2 != 0) {
            @compileError("expected an even number of arguments");
        }
        std.debug.assert(buffer.len >= field_names.len / 2);

        var key: []const u8 = undefined;
        comptime var i = 1;
        inline for (field_names) |name| {
            const e = @field(keyValues, name);
            if (i % 2 == 0) {
                const keyVal = keyValue(@TypeOf(e)){ .key = key, .value = e };
                buffer[i / 2 - 1] = keyVal.resolve();
            } else {
                key = e;
            }
            i += 1;
        }
        return buffer[0 .. field_names.len / 2];
    }

    /// Copy the attributes into a new slice allocated using the provided allocator.
    pub fn dupe(self: Self, allocator: std.mem.Allocator) !?[]Attribute {
        if (self.attributes) |attrs| {
            return try allocator.dupe(Attribute, attrs);
        } else {
            return null;
        }
    }
};

test "attribute to string" {
    const attr = Attribute{ .key = "name", .value = .{ .string = "value" } };
    const str = try attr.toString(std.testing.allocator);
    defer std.testing.allocator.free(str);

    try std.testing.expectEqualStrings("name=value", str);

    // boolean
    const attr1 = Attribute{ .key = "enabled", .value = .{ .bool = true } };
    const str1 = try attr1.toString(std.testing.allocator);
    defer std.testing.allocator.free(str1);
    try std.testing.expectEqualStrings("enabled=0", str1);

    // int
    const attr2 = Attribute{ .key = "number", .value = .{ .int = 12345 } };
    const str2 = try attr2.toString(std.testing.allocator);
    defer std.testing.allocator.free(str2);
    try std.testing.expectEqualStrings("number=12345", str2);
}

test "attribute noalloc to string" {
    const attr = Attribute{ .key = "name", .value = .{ .string = "value" } };
    const str = attr.value.toStringNoAlloc();
    try std.testing.expectEqualStrings("value", str);

    // int and float
    const attr2 = Attribute{ .key = "number", .value = .{ .int = 12345 } };
    const str2 = attr2.value.toStringNoAlloc();
    try std.testing.expectEqualStrings("12345", str2);

    const attr3 = Attribute{ .key = "float", .value = .{ .double = 3.14159 } };
    const str3 = attr3.value.toStringNoAlloc();
    try std.testing.expectEqualStrings("3.14159", str3);
}

test "attribute empty string to string" {
    const attrs = &[_]Attribute{};
    for (attrs) |attr| {
        const str = try attr.toString(std.testing.allocator);
        defer std.testing.allocator.free(str);
        try std.testing.expectEqualStrings("", str);
    }
}

test "attributes are read from list of strings" {
    const val1: []const u8 = "value1";
    const val2: []const u8 = "value2";
    const attributes = try Attributes.from(std.testing.allocator, .{
        "name",  val1,
        "name2", val2,
        "name3", @as(u64, 456),
        "name4", false,
    });
    defer if (attributes) |a| std.testing.allocator.free(a);

    try std.testing.expect(attributes.?.len == 4);
    try std.testing.expectEqualStrings("name", attributes.?[0].key);
    try std.testing.expectEqualStrings("value1", attributes.?[0].value.string);
    try std.testing.expectEqualStrings("name2", attributes.?[1].key);
    try std.testing.expectEqualStrings("value2", attributes.?[1].value.string);
    try std.testing.expectEqual(@as(i64, 456), attributes.?[2].value.int);
    try std.testing.expectEqual(false, attributes.?[3].value.bool);
}

test "attributes from unit return null" {
    const attributes = try Attributes.from(std.testing.allocator, .{});
    defer if (attributes) |a| std.testing.allocator.free(a);
    try std.testing.expectEqual(null, attributes);
}

test "attributes built for slice" {
    const val1: []const u8 = "value1";
    const val2: []const u8 = "value2";

    var list = [_]Attribute{
        .{ .key = "name", .value = .{ .string = val1 } },
        .{ .key = "name2", .value = .{ .string = val2 } },
        .{ .key = "name3", .value = .{ .int = @as(u64, 456) } },
        .{ .key = "name4", .value = .{ .bool = false } },
    };

    const attrs = Attributes.with(&list);
    try std.testing.expect(attrs.attributes.?.len == 4);
    try std.testing.expectEqualStrings("name", attrs.attributes.?[0].key);
    try std.testing.expectEqualStrings("value1", attrs.attributes.?[0].value.string);
    try std.testing.expectEqualStrings("name2", attrs.attributes.?[1].key);
    try std.testing.expectEqualStrings("value2", attrs.attributes.?[1].value.string);
    try std.testing.expectEqual(@as(i64, 456), attrs.attributes.?[2].value.int);
    try std.testing.expectEqual(false, attrs.attributes.?[3].value.bool);
}

test "attributes equality" {
    const val1: []const u8 = "value1";
    const val2: []const u8 = "value2";

    var list1 = [_]Attribute{
        .{ .key = "name", .value = .{ .string = val1 } },
        .{ .key = "name2", .value = .{ .string = val2 } },
        .{ .key = "name3", .value = .{ .int = @as(u64, 456) } },
        .{ .key = "name4", .value = .{ .bool = false } },
    };

    var list2 = [_]Attribute{
        .{ .key = "name", .value = .{ .string = val1 } },
        .{ .key = "name2", .value = .{ .string = val2 } },
        .{ .key = "name3", .value = .{ .int = @as(u64, 456) } },
        .{ .key = "name4", .value = .{ .bool = false } },
    };

    const a1 = Attributes.with(&list1);
    const a2 = Attributes.with(&list2);

    try std.testing.expectEqualDeep(a1, a2);
    try std.testing.expect(Attributes.HashContext.eql(Attributes.HashContext{}, a1, a2));
}
