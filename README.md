# Sticky Note MCP Server

A lightweight [Model Context Protocol](https://modelcontextprotocol.io) server that acts as a key-value store you can use to remember things without keeping them in your context window. Built in PowerShell, runs over stdio.

## Tools

| Tool        | Description                                              |
| ----------- | -------------------------------------------------------- |
| `set`       | Set a sticky note (key-value pair)                       |
| `get`       | Get a note's value by key                                |
| `remove`    | Remove a note by key                                     |
| `list`      | List all notes and their values                          |
| `list-keys` | List note keys, with optional substring filter           |
| `save`      | Serialize all notes to a JSON file on disk               |
| `load`      | Load notes from a previously saved JSON file             |

## Requirements

- **PowerShell 5.1** (`powershell.exe`) — this is the target runtime. Do not use `pwsh` / PowerShell 7+.
  All code must remain compatible with 5.1 (no PS 7+ syntax like ternary `?:`, null-coalescing `??`, `ForEach-Object -Parallel`, etc.).

## Usage

### MCP Client Configuration

Add to your MCP client config (e.g. `mcp.json`, Claude Desktop, VS Code, etc.):

```json
{
  "servers": {
    "stickynote": {
      "type": "stdio",
      "command": "powershell.exe",
      "args": ["-NoProfile", "-File", "C:\\path\\to\\StickyNote.ps1"]
    }
  }
}
```

### Persisting Notes

Use the `save` tool to write your notes to a JSON file:

```
save { "path": "./my-notes.json" }
```

At the start of a new session, load them back:

```
load { "path": "./my-notes.json" }
```

The `load` tool merges loaded notes with any already in memory, so you can load from multiple files if you want.

## Development

### Running Tests

```
powershell.exe -NoProfile -File StickyNote.Tests.ps1
```

The test harness is standalone (no Pester or other dependencies). It launches the server as a subprocess, sends JSON-RPC messages, and validates responses.

## How It Works

- Reads newline-delimited JSON-RPC 2.0 messages from **stdin**
- Writes responses to **stdout**
- Logs diagnostics to **stderr**
- Implements MCP protocol version `2025-06-18`
- Notes live in an in-memory hashtable during a session
- `save`/`load` serialize to/from a simple JSON file

## License

MIT
