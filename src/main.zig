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
        .{
            .name = "+",
            .bp = .{ 1.1, 1.0 },
        },
        .{
            .name = "*",
            .bp = .{ 2.1, 2.0 },
        },
    };

    const parser = Parser.init(ops);

    const input = "hello + another * world + sdkflj";
    const res = try parser.expr(gpa, input);

    const s = switch (res) {
        .ok => |s| s,
        .parse_err => |p| {
            std.debug.print("{f}\n", .{p});
            return;
        },
    };
    defer s.deinit(gpa);

    std.debug.print("{s} => {f}\n", .{ input, s });
}
