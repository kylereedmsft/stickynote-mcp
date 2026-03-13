<#
.SYNOPSIS
    Sticky Note MCP Server — a key-value store exposed via Model Context Protocol (stdio).

.DESCRIPTION
    A lightweight MCP server that lets AI assistants remember things as key-value pairs.
    Supports saving/loading notes to JSON files for persistence across sessions.

.NOTES
    Transport: stdio (newline-delimited JSON-RPC 2.0)
    Protocol:  MCP 2025-06-18
#>

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ── State ────────────────────────────────────────────────────────────────────

$script:Notes = @{}

# ── Helpers ──────────────────────────────────────────────────────────────────

function Write-Log {
    param([string]$Message)
    [Console]::Error.WriteLine("[StickyNote] $Message")
}

function Send-JsonRpc {
    param([hashtable]$Message)
    $Message['jsonrpc'] = '2.0'
    $json = $Message | ConvertTo-Json -Depth 10 -Compress
    [Console]::Out.WriteLine($json)
    [Console]::Out.Flush()
    Write-Log ">>> $json"
}

function Send-Result {
    param($Id, $Result)
    Send-JsonRpc @{ id = $Id; result = $Result }
}

function Send-Error {
    param($Id, [int]$Code, [string]$Message, $Data = $null)
    $err = @{ code = $Code; message = $Message }
    if ($null -ne $Data) { $err['data'] = $Data }
    Send-JsonRpc @{ id = $Id; error = $err }
}

function New-TextResult {
    param([string]$Text, [bool]$IsError = $false)
    $r = @{ content = @(@{ type = 'text'; text = $Text }) }
    if ($IsError) { $r['isError'] = $true }
    return $r
}

# ── Tool definitions ─────────────────────────────────────────────────────────

$script:ToolDefs = @(
    @{
        name        = 'set'
        description = 'Set a sticky note (key-value pair). Overwrites if the key already exists.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                key   = @{ type = 'string'; description = 'The note key / name' }
                value = @{ type = 'string'; description = 'The note content' }
            }
            required   = @('key', 'value')
        }
    }
    @{
        name        = 'get'
        description = 'Get the value of a sticky note by key.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                key = @{ type = 'string'; description = 'The note key to look up' }
            }
            required   = @('key')
        }
    }
    @{
        name        = 'remove'
        description = 'Remove a sticky note by key.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                key = @{ type = 'string'; description = 'The note key to remove' }
            }
            required   = @('key')
        }
    }
    @{
        name        = 'list'
        description = 'List all sticky note keys and their values.'
        inputSchema = @{
            type       = 'object'
            properties = @{}
        }
    }
    @{
        name        = 'list-keys'
        description = 'List sticky note keys. Optionally filter by a substring (case-insensitive).'
        inputSchema = @{
            type       = 'object'
            properties = @{
                filter = @{ type = 'string'; description = 'Optional substring to filter keys by (case-insensitive)' }
            }
        }
    }
    @{
        name        = 'save'
        description = 'Save all sticky notes to a JSON file so they persist across sessions.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                path = @{ type = 'string'; description = 'File path to save notes to (e.g. ./notes.json)' }
            }
            required   = @('path')
        }
    }
    @{
        name        = 'load'
        description = 'Load sticky notes from a previously saved JSON file. Merges with any existing notes in memory.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                path = @{ type = 'string'; description = 'File path to load notes from' }
            }
            required   = @('path')
        }
    }
)

# ── Tool handlers ────────────────────────────────────────────────────────────

function Invoke-Tool {
    param([string]$Name, [hashtable]$Arguments)

    switch ($Name) {
        'set' {
            $key = $Arguments['key']
            $val = $Arguments['value']
            $script:Notes[$key] = $val
            return New-TextResult "Set '$key'."
        }
        'get' {
            $key = $Arguments['key']
            if ($script:Notes.ContainsKey($key)) {
                return New-TextResult $script:Notes[$key]
            }
            return New-TextResult "Key '$key' not found." -IsError $true
        }
        'remove' {
            $key = $Arguments['key']
            if ($script:Notes.ContainsKey($key)) {
                $script:Notes.Remove($key)
                return New-TextResult "Removed '$key'."
            }
            return New-TextResult "Key '$key' not found." -IsError $true
        }
        'list' {
            if ($script:Notes.Count -eq 0) {
                return New-TextResult '(no notes)'
            }
            $lines = $script:Notes.GetEnumerator() | Sort-Object Name | ForEach-Object {
                "$($_.Name): $($_.Value)"
            }
            return New-TextResult ($lines -join "`n")
        }
        'list-keys' {
            $keys = @($script:Notes.Keys | Sort-Object)
            $filter = $Arguments['filter']
            if ($filter) {
                $keys = @($keys | Where-Object { $_ -like "*$filter*" })
            }
            if ($keys.Count -eq 0) {
                return New-TextResult '(no matching keys)'
            }
            return New-TextResult ($keys -join "`n")
        }
        'save' {
            $path = $Arguments['path']
            try {
                $script:Notes | ConvertTo-Json -Depth 10 | Set-Content -Path $path -Encoding UTF8
                return New-TextResult "Saved $($script:Notes.Count) note(s) to $path."
            }
            catch {
                return New-TextResult "Failed to save: $_" -IsError $true
            }
        }
        'load' {
            $path = $Arguments['path']
            try {
                if (-not (Test-Path $path)) {
                    return New-TextResult "File not found: $path" -IsError $true
                }
                $loaded = Get-Content -Path $path -Raw | ConvertFrom-Json
                foreach ($prop in $loaded.PSObject.Properties) {
                    $script:Notes[$prop.Name] = [string]$prop.Value
                }
                return New-TextResult "Loaded notes from $path. Now have $($script:Notes.Count) note(s)."
            }
            catch {
                return New-TextResult "Failed to load: $_" -IsError $true
            }
        }
        default {
            return $null # handled as protocol error by caller
        }
    }
}

# ── MCP message dispatcher ──────────────────────────────────────────────────

function Handle-Message {
    param($Msg)

    $method = $Msg.method
    $id     = if ($Msg.PSObject.Properties['id']) { $Msg.id } else { $null }

    switch ($method) {
        'initialize' {
            Send-Result $id @{
                protocolVersion = '2025-06-18'
                capabilities    = @{
                    tools = @{}
                }
                serverInfo      = @{
                    name    = 'stickynote-mcp'
                    title   = 'Sticky Note'
                    version = '1.0.0'
                }
                instructions    = 'Use the Sticky Note tools to remember key-value pairs. Use save/load to persist notes to disk.'
            }
        }
        'notifications/initialized' {
            Write-Log 'Client initialized.'
            # Notification — no response
        }
        'ping' {
            Send-Result $id @{}
        }
        'tools/list' {
            Send-Result $id @{ tools = $script:ToolDefs }
        }
        'tools/call' {
            $toolName = $Msg.params.name
            $args_    = @{}
            if ($null -ne $Msg.params.arguments) {
                # ConvertFrom-Json gives PSCustomObject; convert to hashtable
                foreach ($p in $Msg.params.arguments.PSObject.Properties) {
                    $args_[$p.Name] = $p.Value
                }
            }
            $result = Invoke-Tool -Name $toolName -Arguments $args_
            if ($null -eq $result) {
                Send-Error $id -32602 "Unknown tool: $toolName"
            }
            else {
                Send-Result $id $result
            }
        }
        default {
            if ($null -ne $id) {
                Send-Error $id -32601 "Method not found: $method"
            }
            else {
                Write-Log "Ignoring unknown notification: $method"
            }
        }
    }
}

# ── Main loop ────────────────────────────────────────────────────────────────

Write-Log 'Sticky Note MCP server starting (stdio)...'

try {
    while ($null -ne ($line = [Console]::In.ReadLine())) {
        $line = $line.Trim()
        if ($line -eq '') { continue }

        Write-Log "<<< $line"

        try {
            $msg = $line | ConvertFrom-Json
        }
        catch {
            Write-Log "Invalid JSON: $_"
            # If we can't parse it, we can't know the id — send a generic parse error
            Send-JsonRpc @{
                id    = $null
                error = @{ code = -32700; message = 'Parse error' }
            }
            continue
        }

        try {
            Handle-Message $msg
        }
        catch {
            Write-Log "Handler error: $_"
            $errId = if ($msg.PSObject.Properties['id']) { $msg.id } else { $null }
            if ($null -ne $errId) {
                Send-Error $errId -32603 "Internal error: $_"
            }
        }
    }
}
finally {
    Write-Log 'Stdin closed. Shutting down.'
}
