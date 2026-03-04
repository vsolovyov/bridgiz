const std = @import("std");
const json = std.json;

const gpa = std.testing.allocator;

const Ctx = struct {
    arena: std.heap.ArenaAllocator,
    child: std.process.Child,

    fn init() !Ctx {
        var arena = std.heap.ArenaAllocator.init(gpa);
        const a = arena.allocator();
        const workspace = try std.fs.cwd().realpathAlloc(a, ".");

        var child = std.process.Child.init(
            &.{ "zig-out/bin/bridgiz", "--workspace", workspace },
            a,
        );
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;
        try child.spawn();

        return .{ .arena = arena, .child = child };
    }

    fn deinit(self: *Ctx) void {
        _ = self.child.kill() catch {};
        self.arena.deinit();
    }

    fn alloc(self: *Ctx) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn send(self: *Ctx, msg: []const u8) !void {
        const stdin = self.child.stdin.?;
        try stdin.writeAll(msg);
        try stdin.writeAll("\n");
    }

    fn recv(self: *Ctx) !json.Value {
        const stdout = self.child.stdout.?;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        var byte: [1]u8 = undefined;
        while (true) {
            const n = stdout.read(&byte) catch return error.ReadFailed;
            if (n == 0) return error.EndOfStream;
            if (byte[0] == '\n') {
                const line = try buf.toOwnedSlice(self.alloc());
                return (try json.parseFromSlice(json.Value, self.alloc(), line, .{})).value;
            }
            try buf.append(self.alloc(), byte[0]);
        }
    }

    fn initMcp(self: *Ctx) !void {
        try self.send(
            \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test"}}}
        );
        _ = try self.recv();
        try self.send(
            \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        );
    }

    fn callTool(self: *Ctx, name: []const u8, args_json: []const u8) !json.Value {
        const msg = try std.fmt.allocPrint(self.alloc(),
            \\{{"jsonrpc":"2.0","id":99,"method":"tools/call","params":{{"name":"{s}","arguments":{s}}}}}
        , .{ name, args_json });
        try self.send(msg);
        return self.recv();
    }

    fn toolArgs(self: *Ctx, file: []const u8, line: i64, col: i64) ![]const u8 {
        return std.fmt.allocPrint(self.alloc(),
            \\{{"file":"{s}","line":{d},"column":{d}}}
        , .{ file, line, col });
    }

    fn fileArg(self: *Ctx, file: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.alloc(),
            \\{{"file":"{s}"}}
        , .{file});
    }

    fn lspZig(self: *Ctx) ![]const u8 {
        const workspace = try std.fs.cwd().realpathAlloc(self.alloc(), ".");
        return std.fmt.allocPrint(self.alloc(), "{s}/src/lsp.zig", .{workspace});
    }
};

fn getResult(resp: json.Value) json.Value {
    return resp.object.get("result").?;
}

fn getToolText(resp: json.Value) []const u8 {
    const result = getResult(resp);
    const content = result.object.get("content").?.array.items;
    return content[0].object.get("text").?.string;
}

test "initialize" {
    var ctx = try Ctx.init();
    defer ctx.deinit();

    try ctx.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test"}}}
    );
    const resp = try ctx.recv();
    const info = getResult(resp).object.get("serverInfo").?;
    try std.testing.expectEqualStrings("bridgiz", info.object.get("name").?.string);
}

test "tools/list" {
    var ctx = try Ctx.init();
    defer ctx.deinit();
    try ctx.initMcp();

    try ctx.send(
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
    );
    const resp = try ctx.recv();
    const tools = getResult(resp).object.get("tools").?.array.items;
    try std.testing.expectEqual(6, tools.len);

    const expected = [_][]const u8{ "diagnostics", "hover", "goto_definition", "find_references", "document_symbols", "code_actions" };
    for (tools, 0..) |tool, i| {
        try std.testing.expectEqualStrings(expected[i], tool.object.get("name").?.string);
    }
}

test "hover" {
    var ctx = try Ctx.init();
    defer ctx.deinit();
    try ctx.initMcp();

    // Hover on `LspClient` in the struct decl (lsp.zig line 7, "pub const LspClient")
    const file = try ctx.lspZig();
    const resp = try ctx.callTool("hover", try ctx.toolArgs(file, 7, 16));
    const text = getToolText(resp);
    try std.testing.expect(std.mem.indexOf(u8, text, "LspClient") != null);
}

test "goto_definition" {
    var ctx = try Ctx.init();
    defer ctx.deinit();
    try ctx.initMcp();

    // Goto definition on `json` (lsp.zig line 2: "const json = std.json")
    const file = try ctx.lspZig();
    const resp = try ctx.callTool("goto_definition", try ctx.toolArgs(file, 2, 7));
    const text = getToolText(resp);
    // Should resolve to std lib
    try std.testing.expect(text.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, text, ":") != null);
}

test "find_references" {
    var ctx = try Ctx.init();
    defer ctx.deinit();
    try ctx.initMcp();

    // Find references to `alloc` field (lsp.zig line 8: "alloc: Allocator")
    const file = try ctx.lspZig();
    const resp = try ctx.callTool("find_references", try ctx.toolArgs(file, 8, 5));
    const text = getToolText(resp);
    try std.testing.expect(std.mem.count(u8, text, "\n") >= 5);
}

test "document_symbols" {
    var ctx = try Ctx.init();
    defer ctx.deinit();
    try ctx.initMcp();

    const file = try ctx.lspZig();
    const resp = try ctx.callTool("document_symbols", try ctx.fileArg(file));
    const text = getToolText(resp);
    try std.testing.expect(std.mem.indexOf(u8, text, "LspClient") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "function") != null);
}

test "code_actions" {
    var ctx = try Ctx.init();
    defer ctx.deinit();
    try ctx.initMcp();

    // Code actions at line 1 — ZLS typically offers "organize imports"
    const file = try ctx.lspZig();
    const resp = try ctx.callTool("code_actions", try ctx.toolArgs(file, 1, 1));
    const text = getToolText(resp);
    // Should return something (at minimum organize imports)
    try std.testing.expect(text.len > 0);
}

test "ping" {
    var ctx = try Ctx.init();
    defer ctx.deinit();
    try ctx.initMcp();

    try ctx.send(
        \\{"jsonrpc":"2.0","id":2,"method":"ping"}
    );
    const resp = try ctx.recv();
    try std.testing.expect(resp.object.get("result") != null);
}

test "unknown method" {
    var ctx = try Ctx.init();
    defer ctx.deinit();
    try ctx.initMcp();

    try ctx.send(
        \\{"jsonrpc":"2.0","id":2,"method":"bogus/method"}
    );
    const resp = try ctx.recv();
    const err = resp.object.get("error").?;
    try std.testing.expectEqual(-32601, err.object.get("code").?.integer);
}
