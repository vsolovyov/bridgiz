const std = @import("std");
const json = std.json;
const lsp = @import("lsp.zig");

const log = std.log.scoped(.bridgiz);

const ToolDef = struct { name: []const u8, desc: []const u8, schema: []const u8 };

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
    .{
        .name = "document_symbols",
        .desc = "List all symbols (functions, types, constants) in a file",
        .schema =
        \\{"type":"object","properties":{"file":{"type":"string","description":"Absolute file path"}},"required":["file"]}
        ,
    },
    .{
        .name = "code_actions",
        .desc = "Get available code actions (fixes, refactors) at a position",
        .schema =
        \\{"type":"object","properties":{"file":{"type":"string","description":"Absolute file path"},"line":{"type":"integer","description":"1-based line number"},"column":{"type":"integer","description":"1-based column number"}},"required":["file","line","column"]}
        ,
    },
};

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
        const params = msg.object.get("params") orelse {
            try mcpError(alloc, id, -32602, "Missing params");
            return;
        };
        const result = handleToolCall(alloc, params) catch |e| {
            client.dumpStderr();
            if (e == error.BrokenPipe or e == error.EndOfStream or e == error.ReadFailed) {
                client.respawn() catch |re| {
                    log.err("respawn failed: {}", .{re});
                };
            }
            var err_buf: [256]u8 = @splat(0);
            const err_msg = std.fmt.bufPrint(&err_buf, "tool error: {s} (retry may work)", .{@errorName(e)}) catch "tool error";
            try mcpRespond(alloc, id, try toolResultText(alloc, err_msg, true));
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
    const name = getStr(params, "name") orelse return try toolResultText(alloc, "missing tool name", true);
    const args = params.object.get("arguments") orelse @as(json.Value, .{ .object = json.ObjectMap.init(alloc) });

    if (std.mem.eql(u8, name, "diagnostics")) return handleDiagnostics(alloc, args);
    if (std.mem.eql(u8, name, "hover")) return handleHover(alloc, args);
    if (std.mem.eql(u8, name, "goto_definition")) return handleLocationTool(alloc, args, &lsp.LspClient.definition, "No definition found");
    if (std.mem.eql(u8, name, "find_references")) return handleLocationTool(alloc, args, &lsp.LspClient.references, "No references found");
    if (std.mem.eql(u8, name, "document_symbols")) return handleDocumentSymbols(alloc, args);
    if (std.mem.eql(u8, name, "code_actions")) return handleCodeActions(alloc, args);
    return try toolResultText(alloc, "unknown tool", true);
}

fn handleDiagnostics(alloc: std.mem.Allocator, args: json.Value) !json.Value {
    const file = getStr(args, "file") orelse return try toolResultText(alloc, "missing 'file'", true);
    const uri = try fileUri(alloc, file);
    const text = try readFile(alloc, file);
    defer alloc.free(text);

    try client.ensureOpen(uri, text);
    _ = try client.hover(uri, 0, 0); // trigger analysis

    var out: std.ArrayListUnmanaged(u8) = .empty;
    const w = out.writer(alloc);

    if (client.takeDiagnostics(uri)) |diags_val| {
        const diags = diags_val.object.get("diagnostics") orelse
            return try toolResultText(alloc, "No diagnostics", false);
        if (diags.array.items.len == 0) {
            try w.writeAll("No diagnostics");
        } else {
            for (diags.array.items) |d| {
                if (d != .object) continue;
                const range = d.object.get("range") orelse continue;
                if (range != .object) continue;
                const start = range.object.get("start") orelse continue;
                if (start != .object) continue;
                const ln_val = start.object.get("line") orelse continue;
                const col_val = start.object.get("character") orelse continue;
                if (ln_val != .integer or col_val != .integer) continue;
                const sev = if (d.object.get("severity")) |sv|
                    if (sv == .integer) switch (sv.integer) {
                        1 => @as([]const u8, "error"),
                        2 => "warning",
                        3 => "info",
                        4 => "hint",
                        else => "?",
                    } else "?"
                else
                    "?";
                const msg = if (d.object.get("message")) |m|
                    if (m == .string) m.string else "?"
                else
                    "?";
                try w.print("{s}:{d}:{d}: {s}: {s}\n", .{ file, ln_val.integer + 1, col_val.integer + 1, sev, msg });
            }
        }
    } else {
        try w.writeAll("No diagnostics received");
    }

    return try toolResultText(alloc, out.items, false);
}

fn handleHover(alloc: std.mem.Allocator, args: json.Value) !json.Value {
    const file = getStr(args, "file") orelse return try toolResultText(alloc, "missing 'file'", true);
    const line = getInt(args, "line") orelse return try toolResultText(alloc, "missing 'line'", true);
    const col = getInt(args, "column") orelse return try toolResultText(alloc, "missing 'column'", true);
    const uri = try fileUri(alloc, file);
    const text = try readFile(alloc, file);
    defer alloc.free(text);

    try client.ensureOpen(uri, text);
    const result = try client.hover(uri, line - 1, col - 1);

    if (result == .null) return try toolResultText(alloc, "No hover information", false);

    const contents = result.object.get("contents") orelse
        return try toolResultText(alloc, "No hover information", false);
    const text_out = switch (contents) {
        .string => |s| s,
        .object => |o| if (o.get("value")) |v| if (v == .string) v.string else null else null,
        else => null,
    } orelse return try toolResultText(alloc, "No hover information", false);
    return try toolResultText(alloc, text_out, false);
}

const LspPositionFn = *const fn (*lsp.LspClient, []const u8, i64, i64) anyerror!json.Value;

fn handleLocationTool(
    alloc: std.mem.Allocator,
    args: json.Value,
    lsp_fn: LspPositionFn,
    comptime empty_msg: []const u8,
) !json.Value {
    const file = getStr(args, "file") orelse return try toolResultText(alloc, "missing 'file'", true);
    const line = getInt(args, "line") orelse return try toolResultText(alloc, "missing 'line'", true);
    const col = getInt(args, "column") orelse return try toolResultText(alloc, "missing 'column'", true);
    const uri = try fileUri(alloc, file);
    const text = try readFile(alloc, file);
    defer alloc.free(text);

    try client.ensureOpen(uri, text);
    const result = try lsp_fn(&client, uri, line - 1, col - 1);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    try fmtLocations(out.writer(alloc), result);
    return try toolResultText(alloc, if (out.items.len > 0) out.items else empty_msg, false);
}

fn handleDocumentSymbols(alloc: std.mem.Allocator, args: json.Value) !json.Value {
    const file = getStr(args, "file") orelse return try toolResultText(alloc, "missing 'file'", true);
    const uri = try fileUri(alloc, file);
    const text = try readFile(alloc, file);
    defer alloc.free(text);

    try client.ensureOpen(uri, text);
    const result = try client.documentSymbols(uri);

    if (result != .array or result.array.items.len == 0)
        return try toolResultText(alloc, "No symbols found", false);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    const w = out.writer(alloc);
    try fmtSymbols(w, result.array.items, 0);
    return try toolResultText(alloc, out.items, false);
}

fn handleCodeActions(alloc: std.mem.Allocator, args: json.Value) !json.Value {
    const file = getStr(args, "file") orelse return try toolResultText(alloc, "missing 'file'", true);
    const line = getInt(args, "line") orelse return try toolResultText(alloc, "missing 'line'", true);
    const col = getInt(args, "column") orelse return try toolResultText(alloc, "missing 'column'", true);
    const uri = try fileUri(alloc, file);
    const text = try readFile(alloc, file);
    defer alloc.free(text);

    try client.ensureOpen(uri, text);
    const result = try client.codeAction(uri, line - 1, col - 1);

    if (result != .array or result.array.items.len == 0)
        return try toolResultText(alloc, "No code actions available", false);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    const w = out.writer(alloc);
    for (result.array.items) |action| {
        if (action != .object) continue;
        const title = if (action.object.get("title")) |t| if (t == .string) t.string else "?" else "?";
        const kind = if (action.object.get("kind")) |k| if (k == .string) k.string else "" else "";
        if (kind.len > 0) {
            try w.print("[{s}] {s}\n", .{ kind, title });
        } else {
            try w.print("{s}\n", .{title});
        }
    }
    return try toolResultText(alloc, out.items, false);
}

// -- helpers --

fn readLine(alloc: std.mem.Allocator, file: std.fs.File) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);
    var byte: [1]u8 = undefined;
    while (true) {
        const n = file.read(&byte) catch return error.ReadFailed;
        if (n == 0) {
            if (buf.items.len > 0) return try buf.toOwnedSlice(alloc);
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

const symbol_kinds = [_][]const u8{
    "", "file", "module", "namespace", "package", "class", "method",
    "property", "field", "constructor", "enum", "interface", "function",
    "variable", "constant", "string", "number", "boolean", "array",
    "object", "key", "null", "enum_member", "struct", "event",
    "operator", "type_parameter",
};

fn fmtSymbols(w: anytype, symbols: []const json.Value, depth: usize) !void {
    for (symbols) |sym| {
        if (sym != .object) continue;
        const name = if (sym.object.get("name")) |n| if (n == .string) n.string else "?" else "?";
        const kind_num = if (sym.object.get("kind")) |k| if (k == .integer) k.integer else 0 else 0;
        const kind: []const u8 = if (kind_num >= 0 and kind_num < symbol_kinds.len)
            symbol_kinds[@intCast(kind_num)]
        else
            "?";

        var line_num: i64 = 0;
        if (sym.object.get("range") orelse sym.object.get("location")) |loc| {
            const range = if (loc == .object and loc.object.get("range") != null)
                loc.object.get("range").?
            else
                loc;
            if (range == .object) {
                if (range.object.get("start")) |start| {
                    if (start == .object) {
                        if (start.object.get("line")) |ln| {
                            if (ln == .integer) line_num = ln.integer + 1;
                        }
                    }
                }
            }
        }

        for (0..depth) |_| try w.writeAll("  ");
        try w.print("{s} {s}:{d}\n", .{ kind, name, line_num });

        if (sym.object.get("children")) |children| {
            if (children == .array) try fmtSymbols(w, children.array.items, depth + 1);
        }
    }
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
    const uri_val = loc.object.get("uri") orelse return;
    if (uri_val != .string) return;
    const range = loc.object.get("range") orelse return;
    const start = range.object.get("start") orelse return;
    const ln_val = start.object.get("line") orelse return;
    const col_val = start.object.get("character") orelse return;
    if (ln_val != .integer or col_val != .integer) return;
    const path = if (std.mem.startsWith(u8, uri_val.string, "file://")) uri_val.string[7..] else uri_val.string;
    try w.print("{s}:{d}:{d}\n", .{ path, ln_val.integer + 1, col_val.integer + 1 });
}

fn toolResultText(alloc: std.mem.Allocator, text: []const u8, is_err: bool) !json.Value {
    var cobj = json.ObjectMap.init(alloc);
    try cobj.put("type", .{ .string = "text" });
    try cobj.put("text", .{ .string = text });

    var content: std.ArrayListUnmanaged(json.Value) = .empty;
    try content.append(alloc, .{ .object = cobj });

    var result = json.ObjectMap.init(alloc);
    try result.put("content", .{ .array = .{ .items = content.items, .capacity = content.capacity, .allocator = alloc } });
    try result.put("isError", .{ .bool = is_err });
    return .{ .object = result };
}

fn mcpRespond(alloc: std.mem.Allocator, id: ?json.Value, result: json.Value) !void {
    const payload = try json.Stringify.valueAlloc(alloc, result, .{});
    defer alloc.free(payload);
    try mcpWrite(alloc, id, ",\"result\":{s}", .{payload});
}

fn mcpError(alloc: std.mem.Allocator, id: ?json.Value, code: i32, message: []const u8) !void {
    try mcpWrite(alloc, id, ",\"error\":{{\"code\":{d},\"message\":\"{s}\"}}", .{ code, message });
}

fn mcpWrite(alloc: std.mem.Allocator, id: ?json.Value, comptime fmt: []const u8, args: anytype) !void {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(alloc);
    const w = buf.writer(alloc);

    try w.writeAll("{\"jsonrpc\":\"2.0\"");
    if (id) |id_val| {
        const id_json = try json.Stringify.valueAlloc(alloc, id_val, .{});
        defer alloc.free(id_json);
        try w.print(",\"id\":{s}", .{id_json});
    }
    try w.print(fmt ++ "}}\n", args);

    const stdout = std.fs.File.stdout();
    try stdout.writeAll(buf.items);
}
