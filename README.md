# bridgiz

MCP server that exposes [ZLS](https://github.com/zigtools/zls) (Zig Language Server) as tool calls. Lets AI assistants query Zig codebases for type info, definitions, references, and diagnostics.

## Tools

| Tool | Description |
|------|-------------|
| `diagnostics` | Compiler diagnostics for a file |
| `hover` | Type info and docs at a position |
| `goto_definition` | Jump to symbol definition |
| `find_references` | All references to a symbol |
| `document_symbols` | List all symbols (functions, types, constants) in a file |
| `code_actions` | Available fixes and refactors at a position |

All positions are 1-based (line and column).

## Setup

Requires [Zig 0.15+](https://ziglang.org/download/) and [ZLS](https://github.com/zigtools/zls) on PATH.

```sh
zig build
```

### Claude Code

Add to `.mcp.json` in your project root:

```json
{
  "mcpServers": {
    "bridgiz": {
      "command": "/path/to/bridgiz",
      "args": ["--workspace", "/path/to/your/project"]
    }
  }
}
```

## Usage

bridgiz communicates via newline-delimited JSON-RPC on stdin/stdout (MCP protocol). It spawns ZLS as a child process and translates MCP tool calls into LSP requests.

```
bridgiz --workspace /path/to/project [--lsp zls]
```

| Flag | Default | Description |
|------|---------|-------------|
| `--workspace` | `/tmp` | Project root for ZLS |
| `--lsp` | `zls` | LSP server command |

## How it works

```
MCP client (stdin/stdout) <-> bridgiz <-> ZLS (child process, LSP over pipes)
```

- Files are kept open in ZLS across tool calls (didOpen on first access, didChange on subsequent)
- ZLS is automatically restarted if it crashes
- Per-request arena allocator for MCP message handling; separate arena for LSP response JSON
- Diagnostics use a hover request to trigger ZLS analysis, then collect `publishDiagnostics` notifications
