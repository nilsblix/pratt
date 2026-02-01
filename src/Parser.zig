const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

ops: []const Op,

const Parser = @This();

pub fn init(ops: []const Op) Parser {
    return .{
        .ops = ops,
    };
}

pub const Op = struct {
    name: []const u8,
    bp: struct { f32, f32 },
};

const Token = struct {
    const Kind = enum {
        atom,
        op,
        eof,
    };

    const Location = struct { col: usize, row: usize };

    kind: Kind,
    text: []const u8,
    loc: Location,

    fn eof(loc: Location) Token {
        return .{
            .kind = .eof,
            .text = "",
            .loc = loc,
        };
    }

    fn eql(a: Token, b: Token) bool {
        return a.kind == b.kind and std.mem.eql(u8, a.text, b.text);
    }

    fn resultError(self: Token, comptime T: type, message: ParseError.Message) Result(T) {
        return .{
            .parse_err = .{
                .at = self.loc,
                .message = message,
            },
        };
    }
};

fn match(haystack: []const Op, needle: []const u8) ?Op {
    for (haystack) |item| {
        if (std.mem.eql(u8, item.name, needle)) return item;
    }

    return null;
}

fn bindingPower(self: Parser, op: []const u8) ?struct { f32, f32 } {
    for (self.ops) |ex| {
        if (std.mem.eql(u8, ex.name, op)) {
            return ex.bp;
        }
    }

    return null;
}

const Lexer = struct {
    tokens: std.ArrayList(Token),

    fn init(gpa: Allocator, slice: []const u8, ops: []const Op) Allocator.Error!Lexer {
        var l = Lexer{
            .tokens = std.ArrayList(Token).empty,
        };

        var it = std.mem.tokenizeAny(u8, slice, &std.ascii.whitespace);
        while (it.next()) |ident| {
            if (match(ops, ident)) |op| {
                const tok = Token{
                    .kind = .op,
                    .text = op.name,
                    // TODO: Location.
                    .loc = .{ .col = 0, .row = 0 },
                };
                try l.tokens.append(gpa, tok);
                continue;
            }

            const tok = Token{
                .kind = .atom,
                .text = ident,
                // TODO: Location.
                .loc = .{ .col = 0, .row = 0 },
            };
            try l.tokens.append(gpa, tok);
        }

        std.mem.reverse(Token, l.tokens.items);

        return l;
    }

    fn deinit(self: *Lexer, gpa: Allocator) void {
        self.tokens.deinit(gpa);
    }

    fn next(self: *Lexer) Token {
        // TODO: Location.
        return self.tokens.pop() orelse Token.eof(.{ .col = 0, .row = 0 });
    }

    fn consume(self: *Lexer) void {
        _ = self.tokens.pop();
    }

    fn peek(self: *Lexer) Token {
        // TODO: Location.
        return self.tokens.getLastOrNull() orelse Token.eof(.{ .col = 0, .row = 0 });
    }
};

const S = union(enum) {
    atom: []const u8,
    cons: struct { []const u8, []const S },

    pub fn deinit(self: S, gpa: Allocator) void {
        switch (self) {
            .atom => {},
            .cons => |c| {
                _, const rest = c;
                for (rest) |item| {
                    item.deinit(gpa);
                }
                gpa.free(rest);
            },
        }
    }

    pub fn format(self: S, w: *Writer) Writer.Error!void {
        switch (self) {
            .atom => |a| {
                try w.print("{s}", .{a});
            },
            .cons => |c| {
                const head, const rest = c;
                try w.print("({s}", .{head});
                for (rest) |s| {
                    try w.print(" {f}", .{s});
                }
                try w.print(")", .{});
            },
        }
    }
};

const ParseError = struct {
    const Message = union(enum) {
        mismatch: struct { expected: Token.Kind, got: Token.Kind },
        unknown_op: Token,

        pub fn format(self: Message, w: *Writer) Writer.Error!void {
            switch (self) {
                .mismatch => |m| {
                    try w.print("unexpected token: expected '{}', got '{}'", .{ m.expected, m.got });
                },
                .unknown_op => |u| {
                    try w.print("unknown operator: '{s}'", .{u.text});
                },
            }
        }
    };

    at: Token.Location,
    message: Message,

    pub fn format(self: ParseError, w: *Writer) Writer.Error!void {
        try w.print("{d}:{d}: error: {f}", .{ self.at.col, self.at.row, self.message });
    }
};

fn Result(comptime Return: type) type {
    return union(enum) {
        parse_err: ParseError,
        ok: Return,
    };
}

fn parse(self: Parser, gpa: Allocator, l: *Lexer, min_bp: f32) Allocator.Error!Result(S) {
    const tok = l.next();
    var lhs = switch (tok.kind) {
        .atom => S{ .atom = tok.text },
        .op, .eof => return tok.resultError(S, .{ .mismatch = .{ .expected = .atom, .got = tok.kind } }),
    };

    // If some error occurs, we want to free the unfinished AST. A simple
    // errdefer doesn't suffice here, as there is a difference between Zig's
    // builtin-error handling and Result's parse_error.
    //
    // The deinit calls here are mutually exclusive, and no double-free will be
    // encountered.
    var parse_error = false;
    errdefer lhs.deinit(gpa);
    defer {
        if (parse_error) {
            lhs.deinit(gpa);
        }
    }

    while (true) {
        const peeked = l.peek();
        const op = switch (peeked.kind) {
            .eof => break,
            .op => peeked.text,
            // The lexer defaults to producing atoms when no corresponding
            // operation was found.
            .atom => {
                parse_error = true;
                return peeked.resultError(S, .{ .unknown_op = peeked });
            },
        };

        const l_bp, const r_bp = self.bindingPower(op) orelse {
            parse_error = true;
            return peeked.resultError(S, .{ .unknown_op = peeked });
        };

        if (l_bp < min_bp) {
            break;
        }

        l.consume();

        const rhs = rhs: {
            const res = try self.parse(gpa, l, r_bp);
            switch (res) {
                .ok => |s| break :rhs s,
                .parse_err => |p| {
                    parse_error = true;
                    return Result(S){ .parse_err = p };
                },
            }
        };

        const args = try gpa.alloc(S, 2);
        args[0] = lhs;
        args[1] = rhs;
        lhs = S{ .cons = .{ op, args } };
    }

    return Result(S){ .ok = lhs };
}

pub fn expr(self: Parser, gpa: Allocator, input: []const u8) Allocator.Error!Result(S) {
    var l = try Lexer.init(gpa, input, self.ops);
    defer l.deinit(gpa);
    return try self.parse(gpa, &l, 0.0);
}

test "expr" {
    var debug_alloc = std.heap.DebugAllocator(.{}).init;
    defer _ = debug_alloc.deinit();
    const gpa = debug_alloc.allocator();

    const ops: []const Op = &.{
        .{ .name = "+", .bp = .{ 1.1, 1.0 } },
    };
    const input = "hello + world";
    const parser = init(ops);
    const res = try parser.expr(gpa, input);
    const s = switch (res) {
        .ok => |s| s,
        .parse_err => |e| {
            std.log.err("error: {f}\n", .{e});
            return;
        },
    };

    defer s.deinit(gpa);

    const got = try std.fmt.allocPrint(gpa, "{f}", .{s});
    defer gpa.free(got);

    const expected = "(+ hello world)";
    try std.testing.expectEqualStrings(expected, got);
}

test "advanced expr" {
    var debug_alloc = std.heap.DebugAllocator(.{}).init;
    defer _ = debug_alloc.deinit();
    const gpa = debug_alloc.allocator();

    const ops: []const Op = &.{
        .{ .name = "+", .bp = .{ 1.1, 1.0 } },
        .{ .name = "*", .bp = .{ 2.1, 2.0 } },
        .{ .name = "out", .bp = .{ 3.0, 3.1 } },
    };
    const input = "hello + world out what?? * omg";
    const parser = init(ops);
    const res = try parser.expr(gpa, input);
    const s = switch (res) {
        .ok => |s| s,
        .parse_err => |e| {
            std.log.err("error: {f}\n", .{e});
            return;
        },
    };
    defer s.deinit(gpa);

    const got = try std.fmt.allocPrint(gpa, "{f}", .{s});
    defer gpa.free(got);

    const expected = "(+ hello (* (out world what??) omg))";
    try std.testing.expectEqualStrings(expected, got);
}

test "eof" {
    var debug_alloc = std.heap.DebugAllocator(.{}).init;
    defer _ = debug_alloc.deinit();
    const gpa = debug_alloc.allocator();

    const ops: []const Op = &.{
        .{ .name = "+", .bp = .{ 1.1, 1.0 } },
        .{ .name = "*", .bp = .{ 2.1, 2.0 } },
        .{ .name = "out", .bp = .{ 3.0, 3.1 } },
    };
    const input = "";
    const parser = init(ops);
    const res = try parser.expr(gpa, input);
    switch (res) {
        .ok => return error.TestExpectedEqual,
        .parse_err => |p| {
            const got = try std.fmt.allocPrint(gpa, "{f}", .{p});
            defer gpa.free(got);

            // TODO: Location
            const exp = "0:0: error: unexpected token: expected '.atom', got '.eof'";
            try std.testing.expectEqualStrings(exp, got);
        },
    }
}

test "mismatch" {
    var debug_alloc = std.heap.DebugAllocator(.{}).init;
    defer _ = debug_alloc.deinit();
    const gpa = debug_alloc.allocator();

    const ops: []const Op = &.{
        .{ .name = "+", .bp = .{ 1.1, 1.0 } },
        .{ .name = "*", .bp = .{ 2.1, 2.0 } },
        .{ .name = "out", .bp = .{ 3.0, 3.1 } },
    };
    const input = "hello + * world oops + omg";
    const parser = init(ops);
    const res = try parser.expr(gpa, input);
    switch (res) {
        .ok => return error.TestExpectedEqual,
        .parse_err => |p| {
            const got = try std.fmt.allocPrint(gpa, "{f}", .{p});
            defer gpa.free(got);

            // TODO: Location
            const exp = "0:0: error: unexpected token: expected '.atom', got '.op'";
            try std.testing.expectEqualStrings(exp, got);
        },
    }
}

test "unknown op" {
    var debug_alloc = std.heap.DebugAllocator(.{}).init;
    defer _ = debug_alloc.deinit();
    const gpa = debug_alloc.allocator();

    const ops: []const Op = &.{
        .{ .name = "+", .bp = .{ 1.1, 1.0 } },
        .{ .name = "*", .bp = .{ 2.1, 2.0 } },
        .{ .name = "out", .bp = .{ 3.0, 3.1 } },
    };
    const input = "hello oops world + omg";
    const parser = init(ops);
    const res = try parser.expr(gpa, input);
    switch (res) {
        .ok => return error.TestExpectedEqual,
        .parse_err => |p| {
            const got = try std.fmt.allocPrint(gpa, "{f}", .{p});
            defer gpa.free(got);

            // TODO: Location
            const exp = "0:0: error: unknown operator: 'oops'";
            try std.testing.expectEqualStrings(exp, got);
        },
    }
}

test "lexer" {
    var debug_alloc = std.heap.DebugAllocator(.{}).init;
    defer _ = debug_alloc.deinit();
    const gpa = debug_alloc.allocator();

    const ops: []const Op = &.{
        .{ .name = "+", .bp = .{ 1.1, 1.0 } },
        .{ .name = "*", .bp = .{ 2.1, 2.0 } },
        .{ .name = "out", .bp = .{ 3.0, 3.1 } },
        .{ .name = "-", .bp = .{ 1.1, 1.0 } },
        .{ .name = "++", .bp = .{ 4.1, 4.0 } },
    };
    const input = "21 + world * is out there - brother ++ - l_to_the_og";
    var l = try Lexer.init(gpa, input, ops);
    defer l.deinit(gpa);

    const Exp = struct { kind: Token.Kind, text: []const u8 };

    const expected: []Exp = @constCast(&[_]Exp{
        .{ .kind = .atom, .text = "21" },
        .{ .kind = .op, .text = ops[0].name },
        .{ .kind = .atom, .text = "world" },
        .{ .kind = .op, .text = ops[1].name },
        .{ .kind = .atom, .text = "is" },
        .{ .kind = .op, .text = ops[2].name },
        .{ .kind = .atom, .text = "there" },
        .{ .kind = .op, .text = ops[3].name },
        .{ .kind = .atom, .text = "brother" },
        .{ .kind = .op, .text = ops[4].name },
        .{ .kind = .op, .text = ops[3].name },
        .{ .kind = .atom, .text = "l_to_the_og" },
    });
    std.mem.reverse(Exp, expected);

    try std.testing.expectEqual(expected.len, l.tokens.items.len);
    for (expected, l.tokens.items) |exp, got| {
        try std.testing.expectEqual(exp.kind, got.kind);
        try std.testing.expectEqualStrings(exp.text, got.text);
    }
}
