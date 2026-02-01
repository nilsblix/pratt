const std = @import("std");
const Parser = @import("Parser.zig");
const Op = Parser.Op;

pub fn main() !void {
    var debug_alloc = std.heap.DebugAllocator(.{}).init;
    defer {
        const deinit_status = debug_alloc.deinit();
        if (deinit_status == .leak) {
            std.log.err("memory leak", .{});
        }
    }
    const gpa = debug_alloc.allocator();

    const ops: []const Op = &.{
        .{ .name = "+", .bp = .{ 1.1, 1.0 } },
        .{ .name = "-", .bp = .{ 1.1, 1.0 } },
        .{ .name = "++", .bp = .{ 1.1, 1.0 } },
        .{ .name = "--", .bp = .{ 1.1, 1.0 } },
        .{ .name = "*", .bp = .{ 2.1, 2.0 } },
        .{ .name = "!", .bp = .{ 4.1, 4.0 } },
        .{ .name = ".", .bp = .{ 100.1, 100.0 } },
    };

    var parser = Parser.init(ops);

    const f = std.fs.File.stdout();
    defer f.close();

    var reader_buf: [4096]u8 = undefined;
    var reader = f.reader(&reader_buf);

    loop: while (true) {
        std.debug.print(">> ", .{});
        const input = try reader.interface.takeDelimiter('\n') orelse continue;
        const s = parser.expr(gpa, input) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.Parse => {
                std.debug.print("{f}\n", .{parser.parse_error.?});
                continue :loop;
            },
        };
        defer s.deinit(gpa);

        std.debug.print("{f}\n", .{s});
    }
}
