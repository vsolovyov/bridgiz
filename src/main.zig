const std = @import("std");
const json = std.json;
const lsp = @import("lsp.zig");

const log = std.log.scoped(.bridgiz);

const tool_defs = [_]ToolDef{
    .{
        .name = "diagnostics",
        .desc = "Get compiler diagnostics for a Zig file",
        .schema =
        \\{"type":"object","properties":{"file":{"type":"string","description":"Absolute file path"}},"required":["file"]}
        ,
    },
    .{
        .name = "hover",
        .desc = "Get type info and documentation at a position",
        .schema =
        \\{"type":"object","properties":{"file":{"type":"string","description":"Absolute file path"},"line":{"type":"integer","description":"1-based line number"},"column":{"type":"integer","description":"1-based column number"}},"required":["file","line","column"]}
        ,
    },
    .{
        .name = "goto_definition",
        .desc = "Go to the definition of a symbol at a position",
        .schema =
        \\{"type":"object","properties":{"file":{"type":"string","description":"Absolute file path"},"line":{"type":"integer","description":"1-based line number"},"column":{"type":"integer","description":"1-based column number"}},"required":["file","line","column"]}
        ,
    },
    .{
        .name = "find_references",
        .desc = "Find all references to a symbol at a position",
        .schema =
        \\{"type":"object","properties":{"file":{"type":"string","description":"Absolute file path"},"line":{"type":"integer","description":"1-based line number"},"column":{"type":"integer","description":"1-based column number"}},"required":["file","line","column"]}
        ,
    },
};

const ToolDef = struct { name: []const u8, desc: []const u8, schema: []const u8 };

var client: lsp.LspClient = undefined;

pub fn main() !void {
    var gpa: std.heap.GeneralPurposeAllocator(.{}) = .init;
    const alloc = gpa.allocator();

    var args = try std.process.argsWithAllocator(alloc);
    defer args.deinit();
    _ = args.next();

    var lsp_cmd: []const u8 = "zls";
    var workspace: []const u8 = "/tmp";

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--workspace")) {
            workspace = args.next() orelse return error.MissingWorkspace;
        } else if (std.mem.eql(u8, arg, "--lsp")) {
            lsp_cmd = args.next() orelse return error.MissingLspCmd;
        }
    }

    client = try lsp.LspClient.spawn(alloc, lsp_cmd);
    defer client.deinit();

    const root_uri = try std.fmt.allocPrint(alloc, "file://{s}", .{workspace});
    defer alloc.free(root_uri);
    _ = try client.initialize(root_uri);

    log.info("started, workspace={s}", .{workspace});

    // MCP server loop: read newline-delimited JSON-RPC from stdin
    const stdin_file = std.fs.File.stdin();

    while (true) {
        const line = readLine(alloc, stdin_file) catch return;
        defer alloc.free(line);
        if (line.len == 0) continue;

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        handleMcpMessage(arena.allocator(), line) catch |e| {
            log.err("handle: {}", .{e});
        };
    }
}

fn handleMcpMessage(alloc: std.mem.Allocator, line: []const u8) !void {
    const parsed = try json.parseFromSlice(json.Value, alloc, line, .{});
    defer parsed.deinit();
    const msg = parsed.value;

    const method = getStr(msg, "method") orelse return;
    const id = msg.object.get("id");

    if (std.mem.eql(u8, method, "initialize")) {
        try mcpRespond(alloc, id, try initResult(alloc));
    } else if (std.mem.eql(u8, method, "notifications/initialized")) {
        // noop
    } else if (std.mem.eql(u8, method, "tools/list")) {
        try mcpRespond(alloc, id, try toolsList(alloc));
    } else if (std.mem.eql(u8, method, "tools/call")) {
        const params = msg.object.get("params") orelse return;
        const result = handleToolCall(alloc, params) catch |e| {
            client.dumpStderr();
            if (e == error.BrokenPipe or e == error.EndOfStream or e == error.ReadFailed) {
                client.respawn() catch |re| {
                    log.err("respawn failed: {}", .{re});
                };
            }
            var err_buf: [256]u8 = undefined;
            const err_msg = std.fmt.bufPrint(&err_buf, "tool error: {s} (retry may work)", .{@errorName(e)}) catch "tool error";
            try mcpRespond(alloc, id, toolResultText(alloc, err_msg, true));
            log.err("tool call: {}", .{e});
            return;
        };
        try mcpRespond(alloc, id, result);
    } else if (std.mem.eql(u8, method, "ping")) {
        try mcpRespond(alloc, id, .{ .object = json.ObjectMap.init(alloc) });
    } else {
        try mcpError(alloc, id, -32601, "Method not found");
    }
}

fn initResult(alloc: std.mem.Allocator) !json.Value {
    const s =
        \\{"protocolVersion":"2025-03-26","capabilities":{"tools":{}},"serverInfo":{"name":"bridgiz","version":"0.1.0"}}
    ;
    return (try json.parseFromSlice(json.Value, alloc, s, .{})).value;
}

fn toolsList(alloc: std.mem.Allocator) !json.Value {
    var arr: std.ArrayListUnmanaged(json.Value) = .empty;
    for (tool_defs) |t| {
        var obj = json.ObjectMap.init(alloc);
        try obj.put("name", .{ .string = t.name });
        try obj.put("description", .{ .string = t.desc });
        try obj.put("inputSchema", (try json.parseFromSlice(json.Value, alloc, t.schema, .{})).value);
        try arr.append(alloc, .{ .object = obj });
    }
    var result = json.ObjectMap.init(alloc);
    try result.put("tools", .{ .array = .{ .items = arr.items, .capacity = arr.capacity, .allocator = alloc } });
    return .{ .object = result };
}

fn handleToolCall(alloc: std.mem.Allocator, params: json.Value) !json.Value {
    const name = getStr(params, "name") orelse return toolResultText(alloc, "missing tool name", true);
    const args = params.object.get("arguments") orelse @as(json.Value, .{ .object = json.ObjectMap.init(alloc) });

    if (std.mem.eql(u8, name, "diagnostics")) return handleDiagnostics(alloc, args);
    if (std.mem.eql(u8, name, "hover")) return handleHover(alloc, args);
    if (std.mem.eql(u8, name, "goto_definition")) return handleDefinition(alloc, args);
    if (std.mem.eql(u8, name, "find_references")) return handleReferences(alloc, args);
    return toolResultText(alloc, "unknown tool", true);
}

fn handleDiagnostics(alloc: std.mem.Allocator, args: json.Value) !json.Value {
    const file = getStr(args, "file") orelse return toolResultText(alloc, "missing 'file'", true);
    const uri = try fileUri(alloc, file);
    const text = try readFile(alloc, file);
    defer alloc.free(text);

    try client.ensureOpen(uri, text);
    _ = try client.hover(uri, 0, 0); // trigger analysis

    var out: std.ArrayListUnmanaged(u8) = .empty;
    const w = out.writer(alloc);

    if (client.takeDiagnostics(uri)) |diags_val| {
        const diags = diags_val.object.get("diagnostics") orelse
            return toolResultText(alloc, "No diagnostics", false);
        if (diags.array.items.len == 0) {
            try w.writeAll("No diagnostics");
        } else {
            for (diags.array.items) |d| {
                const range = d.object.get("range") orelse continue;
                const start = range.object.get("start") orelse continue;
                const ln = start.object.get("line").?.integer + 1;
                const col = start.object.get("character").?.integer + 1;
                const sev = if (d.object.get("severity")) |sv| switch (sv.integer) {
                    1 => "error",
                    2 => "warning",
                    3 => "info",
                    4 => "hint",
                    else => "?",
                } else "?";
                const msg = if (d.object.get("message")) |m| m.string else "?";
                try w.print("{s}:{d}:{d}: {s}: {s}\n", .{ file, ln, col, sev, msg });
            }
        }
    } else {
        try w.writeAll("No diagnostics received");
    }

    return toolResultText(alloc, out.items, false);
}

fn handleHover(alloc: std.mem.Allocator, args: json.Value) !json.Value {
    const file = getStr(args, "file") orelse return toolResultText(alloc, "missing 'file'", true);
    const line = getInt(args, "line") orelse return toolResultText(alloc, "missing 'line'", true);
    const col = getInt(args, "column") orelse return toolResultText(alloc, "missing 'column'", true);
    const uri = try fileUri(alloc, file);
    const text = try readFile(alloc, file);
    defer alloc.free(text);

    try client.ensureOpen(uri, text);
    const result = try client.hover(uri, line - 1, col - 1);

    if (result == .null) return toolResultText(alloc, "No hover information", false);

    if (result.object.get("contents")) |contents| {
        if (contents == .string) return toolResultText(alloc, contents.string, false);
        if (contents == .object) {
            if (contents.object.get("value")) |v| return toolResultText(alloc, v.string, false);
        }
    }
    return toolResultText(alloc, "No hover information", false);
}

fn handleDefinition(alloc: std.mem.Allocator, args: json.Value) !json.Value {
    const file = getStr(args, "file") orelse return toolResultText(alloc, "missing 'file'", true);
    const line = getInt(args, "line") orelse return toolResultText(alloc, "missing 'line'", true);
    const col = getInt(args, "column") orelse return toolResultText(alloc, "missing 'column'", true);
    const uri = try fileUri(alloc, file);
    const text = try readFile(alloc, file);
    defer alloc.free(text);

    try client.ensureOpen(uri, text);
    const result = try client.definition(uri, line - 1, col - 1);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    try fmtLocations(out.writer(alloc), result);
    return toolResultText(alloc, if (out.items.len > 0) out.items else "No definition found", false);
}

fn handleReferences(alloc: std.mem.Allocator, args: json.Value) !json.Value {
    const file = getStr(args, "file") orelse return toolResultText(alloc, "missing 'file'", true);
    const line = getInt(args, "line") orelse return toolResultText(alloc, "missing 'line'", true);
    const col = getInt(args, "column") orelse return toolResultText(alloc, "missing 'column'", true);
    const uri = try fileUri(alloc, file);
    const text = try readFile(alloc, file);
    defer alloc.free(text);

    try client.ensureOpen(uri, text);
    const result = try client.references(uri, line - 1, col - 1);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    try fmtLocations(out.writer(alloc), result);
    return toolResultText(alloc, if (out.items.len > 0) out.items else "No references found", false);
}

// -- helpers --

fn readLine(alloc: std.mem.Allocator, file: std.fs.File) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    var byte: [1]u8 = undefined;
    while (true) {
        const n = file.read(&byte) catch return error.ReadFailed;
        if (n == 0) {
            if (buf.items.len > 0) return buf.toOwnedSlice(alloc);
            buf.deinit(alloc);
            return error.EndOfStream;
        }
        if (byte[0] == '\n') {
            const items = std.mem.trimRight(u8, buf.items, "\r");
            const result = try alloc.dupe(u8, items);
            buf.deinit(alloc);
            return result;
        }
        try buf.append(alloc, byte[0]);
    }
}

fn fileUri(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "file://{s}", .{path});
}

fn readFile(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    const f = try std.fs.openFileAbsolute(path, .{});
    defer f.close();
    return f.readToEndAlloc(alloc, 10 * 1024 * 1024);
}

fn getStr(obj: json.Value, key: []const u8) ?[]const u8 {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getInt(obj: json.Value, key: []const u8) ?i64 {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn fmtLocations(w: anytype, val: json.Value) !void {
    if (val == .array) {
        for (val.array.items) |loc| try fmtOneLoc(w, loc);
    } else if (val == .object) {
        try fmtOneLoc(w, val);
    }
}

fn fmtOneLoc(w: anytype, loc: json.Value) !void {
    if (loc != .object) return;
    const uri_s = (loc.object.get("uri") orelse return).string;
    const range = loc.object.get("range") orelse return;
    const start = range.object.get("start") orelse return;
    const ln = start.object.get("line").?.integer + 1;
    const col = start.object.get("character").?.integer + 1;
    const path = if (std.mem.startsWith(u8, uri_s, "file://")) uri_s[7..] else uri_s;
    try w.print("{s}:{d}:{d}\n", .{ path, ln, col });
}

fn toolResultText(alloc: std.mem.Allocator, text: []const u8, is_err: bool) json.Value {
    var cobj = json.ObjectMap.init(alloc);
    cobj.put("type", .{ .string = "text" }) catch {};
    cobj.put("text", .{ .string = text }) catch {};

    var result = json.ObjectMap.init(alloc);
    result.put("content", b: {
        var arr: std.ArrayListUnmanaged(json.Value) = .empty;
        arr.append(alloc, .{ .object = cobj }) catch {};
        break :b .{ .array = .{ .items = arr.items, .capacity = arr.capacity, .allocator = alloc } };
    }) catch {};
    result.put("isError", .{ .bool = is_err }) catch {};
    return .{ .object = result };
}

fn mcpRespond(alloc: std.mem.Allocator, id: ?json.Value, result: json.Value) !void {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(alloc);
    const w = buf.writer(alloc);

    const result_json = try json.Stringify.valueAlloc(alloc, result, .{});
    defer alloc.free(result_json);

    try w.writeAll("{\"jsonrpc\":\"2.0\"");
    if (id) |id_val| {
        const id_json = try json.Stringify.valueAlloc(alloc, id_val, .{});
        defer alloc.free(id_json);
        try w.print(",\"id\":{s}", .{id_json});
    }
    try w.print(",\"result\":{s}}}\n", .{result_json});

    const stdout = std.fs.File.stdout();
    try stdout.writeAll(buf.items);
}

fn mcpError(alloc: std.mem.Allocator, id: ?json.Value, code: i32, message: []const u8) !void {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(alloc);
    const w = buf.writer(alloc);

    try w.writeAll("{\"jsonrpc\":\"2.0\"");
    if (id) |id_val| {
        const id_json = try json.Stringify.valueAlloc(alloc, id_val, .{});
        defer alloc.free(id_json);
        try w.print(",\"id\":{s}", .{id_json});
    }
    try w.print(",\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}\n", .{ code, message });

    const stdout = std.fs.File.stdout();
    try stdout.writeAll(buf.items);
}
