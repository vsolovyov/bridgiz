const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.lsp);

pub const LspClient = struct {
    alloc: Allocator,
    process: std.process.Child,
    lsp_cmd: []const u8,
    root_uri: []const u8 = "",
    next_id: i64 = 1,
    diag_buf: std.StringHashMapUnmanaged(json.Value) = .empty,
    open_versions: std.StringHashMapUnmanaged(i64) = .empty,
    /// Arena for LSP response JSON — reset before each sendRequest
    resp_arena: std.heap.ArenaAllocator,

    pub fn spawn(alloc: Allocator, lsp_cmd: []const u8) !LspClient {
        return .{
            .alloc = alloc,
            .process = try spawnChild(alloc, lsp_cmd),
            .lsp_cmd = lsp_cmd,
            .resp_arena = std.heap.ArenaAllocator.init(alloc),
        };
    }

    pub fn deinit(self: *LspClient) void {
        _ = self.process.kill() catch {};
        self.resp_arena.deinit();
    }

    pub fn respawn(self: *LspClient) !void {
        log.warn("respawning ZLS", .{});
        _ = self.process.kill() catch {};
        self.process = try spawnChild(self.alloc, self.lsp_cmd);
        self.next_id = 1;
        self.open_versions.clearRetainingCapacity();
        _ = try self.doInitialize();
    }

    fn spawnChild(alloc: Allocator, lsp_cmd: []const u8) !std.process.Child {
        var child = std.process.Child.init(&.{lsp_cmd}, alloc);
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;
        try child.spawn();
        return child;
    }

    pub fn dumpStderr(self: *LspClient) void {
        const f = self.process.stderr orelse return;
        var buf: [4096]u8 = undefined;
        const n = f.read(&buf) catch return;
        if (n > 0) log.err("ZLS stderr: {s}", .{buf[0..n]});
    }

    pub fn initialize(self: *LspClient, root_uri: []const u8) !json.Value {
        self.root_uri = root_uri;
        return self.doInitialize();
    }

    fn doInitialize(self: *LspClient) !json.Value {
        const params_tmpl =
            \\{{
            \\  "processId": null,
            \\  "rootUri": "{s}",
            \\  "capabilities": {{
            \\    "textDocument": {{
            \\      "hover": {{ "contentFormat": ["plaintext", "markdown"] }},
            \\      "definition": {{}},
            \\      "references": {{}},
            \\      "publishDiagnostics": {{ "relatedInformation": true }}
            \\    }}
            \\  }}
            \\}}
        ;
        const params_str = try std.fmt.allocPrint(self.alloc, params_tmpl, .{self.root_uri});
        defer self.alloc.free(params_str);

        const parsed = try json.parseFromSlice(json.Value, self.alloc, params_str, .{});
        defer parsed.deinit();

        const resp = try self.sendRequest("initialize", parsed.value);
        const empty_parsed = try json.parseFromSlice(json.Value, self.alloc, "{}", .{});
        defer empty_parsed.deinit();
        try self.sendNotification("initialized", empty_parsed.value);
        return resp;
    }

    pub fn ensureOpen(self: *LspClient, uri: []const u8, text: []const u8) !void {
        const gop = try self.open_versions.getOrPut(self.alloc, uri);
        if (gop.found_existing) {
            gop.value_ptr.* += 1;
            try self.didChange(uri, gop.value_ptr.*, text);
        } else {
            gop.key_ptr.* = try self.alloc.dupe(u8, uri);
            gop.value_ptr.* = 1;
            try self.didOpen(uri, text);
        }
    }

    fn didOpen(self: *LspClient, uri: []const u8, text: []const u8) !void {
        var obj = json.Value{ .object = json.ObjectMap.init(self.alloc) };
        defer obj.object.deinit();

        var td = json.Value{ .object = json.ObjectMap.init(self.alloc) };
        defer td.object.deinit();

        try td.object.put("uri", .{ .string = uri });
        try td.object.put("languageId", .{ .string = "zig" });
        try td.object.put("version", .{ .integer = 1 });
        try td.object.put("text", .{ .string = text });
        try obj.object.put("textDocument", td);

        try self.sendNotification("textDocument/didOpen", obj);
    }

    fn didChange(self: *LspClient, uri: []const u8, version: i64, text: []const u8) !void {
        var obj = json.Value{ .object = json.ObjectMap.init(self.alloc) };
        defer obj.object.deinit();

        var td = json.Value{ .object = json.ObjectMap.init(self.alloc) };
        defer td.object.deinit();

        try td.object.put("uri", .{ .string = uri });
        try td.object.put("version", .{ .integer = version });
        try obj.object.put("textDocument", td);

        // Full document sync
        var change = json.Value{ .object = json.ObjectMap.init(self.alloc) };
        defer change.object.deinit();
        try change.object.put("text", .{ .string = text });

        var changes_arr: std.ArrayListUnmanaged(json.Value) = .empty;
        try changes_arr.append(self.alloc, change);
        try obj.object.put("contentChanges", .{ .array = .{ .items = changes_arr.items, .capacity = changes_arr.capacity, .allocator = self.alloc } });

        try self.sendNotification("textDocument/didChange", obj);
    }

    pub fn hover(self: *LspClient, uri: []const u8, line: i64, col: i64) !json.Value {
        return self.positionRequest("textDocument/hover", uri, line, col);
    }

    pub fn definition(self: *LspClient, uri: []const u8, line: i64, col: i64) !json.Value {
        return self.positionRequest("textDocument/definition", uri, line, col);
    }

    pub fn references(self: *LspClient, uri: []const u8, line: i64, col: i64) !json.Value {
        const template =
            \\{{
            \\  "textDocument": {{ "uri": "{s}" }},
            \\  "position": {{ "line": {d}, "character": {d} }},
            \\  "context": {{ "includeDeclaration": true }}
            \\}}
        ;
        const s = try std.fmt.allocPrint(self.alloc, template, .{ uri, line, col });
        defer self.alloc.free(s);
        const parsed = try json.parseFromSlice(json.Value, self.alloc, s, .{});
        defer parsed.deinit();
        return self.sendRequest("textDocument/references", parsed.value);
    }

    pub fn documentSymbols(self: *LspClient, uri: []const u8) !json.Value {
        const template =
            \\{{ "textDocument": {{ "uri": "{s}" }} }}
        ;
        const s = try std.fmt.allocPrint(self.alloc, template, .{uri});
        defer self.alloc.free(s);
        const parsed = try json.parseFromSlice(json.Value, self.alloc, s, .{});
        defer parsed.deinit();
        return self.sendRequest("textDocument/documentSymbol", parsed.value);
    }

    pub fn codeAction(self: *LspClient, uri: []const u8, line: i64, col: i64) !json.Value {
        const template =
            \\{{
            \\  "textDocument": {{ "uri": "{s}" }},
            \\  "range": {{
            \\    "start": {{ "line": {d}, "character": {d} }},
            \\    "end": {{ "line": {d}, "character": {d} }}
            \\  }},
            \\  "context": {{ "diagnostics": [] }}
            \\}}
        ;
        const s = try std.fmt.allocPrint(self.alloc, template, .{ uri, line, col, line, col });
        defer self.alloc.free(s);
        const parsed = try json.parseFromSlice(json.Value, self.alloc, s, .{});
        defer parsed.deinit();
        return self.sendRequest("textDocument/codeAction", parsed.value);
    }

    pub fn takeDiagnostics(self: *LspClient, uri: []const u8) ?json.Value {
        const kv = self.diag_buf.fetchRemove(uri) orelse return null;
        return kv.value;
    }

    // -- internals --

    fn positionRequest(self: *LspClient, method: []const u8, uri: []const u8, line: i64, col: i64) !json.Value {
        const template =
            \\{{
            \\  "textDocument": {{ "uri": "{s}" }},
            \\  "position": {{ "line": {d}, "character": {d} }}
            \\}}
        ;
        const s = try std.fmt.allocPrint(self.alloc, template, .{ uri, line, col });
        defer self.alloc.free(s);
        const parsed = try json.parseFromSlice(json.Value, self.alloc, s, .{});
        defer parsed.deinit();
        return self.sendRequest(method, parsed.value);
    }

    fn sendRequest(self: *LspClient, method: []const u8, params: json.Value) !json.Value {
        const id = self.next_id;
        self.next_id += 1;
        _ = self.resp_arena.reset(.retain_capacity);

        try self.writeMessage(id, method, params);

        while (true) {
            const msg = try self.readLspMessage();
            if (isResponse(msg, id)) {
                if (msg.object.get("result")) |result| return result;
                if (msg.object.get("error")) |err| {
                    log.err("LSP error: {}", .{err});
                    return err;
                }
                return .null;
            }
            self.handleNotification(msg);
        }
    }

    fn sendNotification(self: *LspClient, method: []const u8, params: json.Value) !void {
        try self.writeMessage(null, method, params);
    }

    fn writeMessage(self: *LspClient, id: ?i64, method: []const u8, params: json.Value) !void {
        const file = self.process.stdin.?;

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.alloc);
        const w = buf.writer(self.alloc);

        const params_json = try json.Stringify.valueAlloc(self.alloc, params, .{});
        defer self.alloc.free(params_json);

        try w.writeAll("{\"jsonrpc\":\"2.0\"");
        if (id) |i| try w.print(",\"id\":{d}", .{i});
        try w.print(",\"method\":\"{s}\",\"params\":{s}}}", .{ method, params_json });

        var hdr_tmp: [64]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_tmp, "Content-Length: {d}\r\n\r\n", .{buf.items.len}) catch unreachable;
        try file.writeAll(hdr);
        try file.writeAll(buf.items);
    }

    fn readLspMessage(self: *LspClient) !json.Value {
        const file = self.process.stdout.?;

        // Read headers byte-by-byte until \r\n\r\n
        var hdr_buf: [4096]u8 = @splat(0);
        var hdr_len: usize = 0;
        while (hdr_len + 1 < hdr_buf.len) {
            const n = file.read(hdr_buf[hdr_len..][0..1]) catch return error.ReadFailed;
            if (n == 0) return error.EndOfStream;
            hdr_len += 1;
            if (hdr_len >= 4 and std.mem.eql(u8, hdr_buf[hdr_len - 4 ..][0..4], "\r\n\r\n")) break;
        }

        // Parse Content-Length from headers
        var content_len: usize = 0;
        const headers = hdr_buf[0..hdr_len];
        var start: usize = 0;
        for (headers, 0..) |c, i| {
            if (c == '\n') {
                const line = std.mem.trimRight(u8, headers[start..i], "\r");
                if (std.mem.startsWith(u8, line, "Content-Length: ")) {
                    content_len = std.fmt.parseInt(usize, line["Content-Length: ".len..], 10) catch 0;
                }
                start = i + 1;
            }
        }
        if (content_len == 0) return error.NoContentLength;

        // Read body
        const body = try self.alloc.alloc(u8, content_len);
        defer self.alloc.free(body);
        const read = file.readAll(body) catch return error.ReadFailed;
        if (read != content_len) return error.EndOfStream;

        const parsed = try json.parseFromSlice(json.Value, self.resp_arena.allocator(), body, .{});
        return parsed.value;
    }

    fn isResponse(msg: json.Value, expected_id: i64) bool {
        if (msg != .object) return false;
        const id_val = msg.object.get("id") orelse return false;
        if (id_val != .integer or id_val.integer != expected_id) return false;
        return msg.object.get("method") == null;
    }

    fn handleNotification(self: *LspClient, msg: json.Value) void {
        const method_val = msg.object.get("method") orelse return;
        if (method_val != .string) return;

        if (std.mem.eql(u8, method_val.string, "textDocument/publishDiagnostics")) {
            const params = msg.object.get("params") orelse return;
            const uri_val = params.object.get("uri") orelse return;
            if (uri_val != .string) return;

            const gop = self.diag_buf.getOrPut(self.alloc, uri_val.string) catch return;
            if (!gop.found_existing) {
                gop.key_ptr.* = self.alloc.dupe(u8, uri_val.string) catch return;
            }
            gop.value_ptr.* = params;
        }
    }
};
