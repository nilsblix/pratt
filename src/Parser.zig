const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

ops: []const Op,
parse_error: ?ParseError = null,

const Parser = @This();

pub fn init(ops: []const Op) Parser {
    return .{
        .ops = ops,
        .parse_error = null,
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
};

fn match(haystack: []const Op, needle: []const u8) ?Op {
    for (haystack) |item| {
        if (std.mem.eql(u8, item.name, needle)) return item;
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

const Error = Allocator.Error || error{Parse};

fn parse(self: Parser, gpa: Allocator, l: *Lexer, min_bp: f32, err: *ParseError) Error!S {
    const tok = l.next();
    var lhs = switch (tok.kind) {
        .atom => S{ .atom = tok.text },
        .op, .eof => {
            err.* = .{
                .at = tok.loc,
                .message = .{ .mismatch = .{ .expected = .atom, .got = tok.kind } },
            };
            return error.Parse;
        },
    };

    var keep_lhs = false;
    defer if (!keep_lhs) lhs.deinit(gpa);

    while (true) {
        const peeked = l.peek();
        const op = switch (peeked.kind) {
            .eof => break,
            .op => peeked.text,
            // The lexer defaults to producing atoms when no corresponding
            // operation was found.
            .atom => {
                err.* = .{ .at = peeked.loc, .message = .{ .unknown_op = peeked } };
                return error.Parse;
            },
        };

        const l_bp, const r_bp = self.infix(op) orelse unreachable;

        if (l_bp < min_bp) {
            break;
        }

        l.consume();

        const rhs = try self.parse(gpa, l, r_bp, err);

        const args = gpa.alloc(S, 2) catch |e| {
            rhs.deinit(gpa);
            return e;
        };
        args[0] = lhs;
        args[1] = rhs;
        lhs = S{ .cons = .{ op, args } };
    }

    keep_lhs = true;
    return lhs;
}

fn infix(self: Parser, op: []const u8) ?struct { f32, f32 } {
    for (self.ops) |ex| {
        if (std.mem.eql(u8, ex.name, op)) {
            return ex.bp;
        }
    }

    return null;
}

pub fn expr(self: *Parser, gpa: Allocator, input: []const u8) Error!S {
    var l = try Lexer.init(gpa, input, self.ops);
    defer l.deinit(gpa);

    var err: ParseError = undefined;
    const parsed = self.parse(gpa, &l, 0.0, &err) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Parse => {
            self.parse_error = err;
            return error.Parse;
        },
    };

    self.parse_error = null;
    return parsed;
}

fn expectS(gpa: Allocator, s: S, exp: []const u8) error{OutOfMemory, TestExpectedEqual}!void {
    const fmt = try std.fmt.allocPrint(gpa, "{f}", .{s});
    defer gpa.free(fmt);
    try std.testing.expectEqualStrings(fmt, exp);
}

test "expr" {
    var debug_alloc = std.heap.DebugAllocator(.{}).init;
    defer _ = debug_alloc.deinit();
    const gpa = debug_alloc.allocator();

    const ops: []const Op = &.{
        .{ .name = "+", .bp = .{ 1.1, 1.0 } },
        .{ .name = "-", .bp = .{ 1.1, 1.0 } },
        .{ .name = "++", .bp = .{ 1.1, 1.0 } },
        .{ .name = "*", .bp = .{ 2.1, 2.0 } },
        .{ .name = "!", .bp = .{ 3.1, 3.0 } },
        .{ .name = ".", .bp = .{ 10.1, 10.0 } },
    };

    var parser = Parser.init(ops);

    var s = try parser.expr(gpa, "hello + world");
    try expectS(gpa, s, "(+ hello world)");
    s.deinit(gpa);

    s = try parser.expr(gpa, "what + is * up ++ meine ! freunde");
    try expectS(gpa, s, "(+ what (++ (* is up) (! meine freunde)))");
    s.deinit(gpa);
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
    var parser = init(ops);
    const res = parser.expr(gpa, input) catch |err| switch (err) {
        error.Parse => {
            const p = parser.parse_error.?;
            const got = try std.fmt.allocPrint(gpa, "{f}", .{p});
            defer gpa.free(got);

            // TODO: Location
            const exp = "0:0: error: unexpected token: expected '.atom', got '.eof'";
            try std.testing.expectEqualStrings(exp, got);
            return;
        },
        else => return err,
    };
    _ = res;
    return error.TestExpectedEqual;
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
    var parser = init(ops);
    const res = parser.expr(gpa, input) catch |err| switch (err) {
        error.Parse => {
            const p = parser.parse_error.?;
            const got = try std.fmt.allocPrint(gpa, "{f}", .{p});
            defer gpa.free(got);

            // TODO: Location
            const exp = "0:0: error: unexpected token: expected '.atom', got '.op'";
            try std.testing.expectEqualStrings(exp, got);
            return;
        },
        else => return err,
    };
    _ = res;
    return error.TestExpectedEqual;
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
    var parser = init(ops);
    const res = parser.expr(gpa, input) catch |err| switch (err) {
        error.Parse => {
            const p = parser.parse_error.?;
            const got = try std.fmt.allocPrint(gpa, "{f}", .{p});
            defer gpa.free(got);

            // TODO: Location
            const exp = "0:0: error: unknown operator: 'oops'";
            try std.testing.expectEqualStrings(exp, got);
            return;
        },
        else => return err,
    };
    _ = res;
    return error.TestExpectedEqual;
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
