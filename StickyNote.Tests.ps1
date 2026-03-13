<#
.SYNOPSIS
    Test harness for the Sticky Note MCP server.

.DESCRIPTION
    Launches StickyNote.ps1 as a subprocess, sends JSON-RPC messages over stdin,
    reads responses from stdout, and validates them. Reports pass/fail for each test.

.EXAMPLE
    powershell.exe -File StickyNote.Tests.ps1
#>

[CmdletBinding()]
param(
    [string]$ServerScript
)

if (-not $ServerScript) {
    $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
    $ServerScript = Join-Path $scriptDir 'StickyNote.ps1'
}

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ── Bookkeeping ──────────────────────────────────────────────────────────────

$script:Passed  = 0
$script:Failed  = 0
$script:NextId  = 1
$script:TempDir = Join-Path ([System.IO.Path]::GetTempPath()) "stickynote-tests-$([guid]::NewGuid().ToString('N').Substring(0,8))"
New-Item -ItemType Directory -Path $script:TempDir -Force | Out-Null

# ── Server process management ────────────────────────────────────────────────

function Start-McpServer {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = 'powershell.exe'
    $psi.Arguments              = "-NoProfile -File `"$ServerScript`""
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardInput  = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.CreateNoWindow         = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    # Drain stderr asynchronously to prevent buffer-full deadlocks
    $proc.BeginErrorReadLine()
    return $proc
}

function Send-Message {
    param([System.Diagnostics.Process]$Proc, [hashtable]$Message)
    $Message['jsonrpc'] = '2.0'
    $json = $Message | ConvertTo-Json -Depth 10 -Compress
    $Proc.StandardInput.WriteLine($json)
    $Proc.StandardInput.Flush()
}

function Send-Request {
    param([System.Diagnostics.Process]$Proc, [string]$Method, $Params = @{})
    $id = $script:NextId++
    Send-Message $Proc @{ id = $id; method = $Method; params = $Params }
    return $id
}

function Send-Notification {
    param([System.Diagnostics.Process]$Proc, [string]$Method, $Params = $null)
    $msg = @{ method = $Method }
    if ($null -ne $Params) { $msg['params'] = $Params }
    Send-Message $Proc $msg
}

function Read-Response {
    param([System.Diagnostics.Process]$Proc)
    $line = $Proc.StandardOutput.ReadLine()
    if ($null -eq $line) { throw "Server closed stdout unexpectedly" }
    return $line | ConvertFrom-Json
}

function Stop-McpServer {
    param([System.Diagnostics.Process]$Proc)
    try {
        $Proc.StandardInput.Close()
        if (-not $Proc.WaitForExit(5000)) {
            $Proc.Kill()
        }
    } catch { }
}

# ── Assertion helpers ────────────────────────────────────────────────────────

function Assert-Equal {
    param($Expected, $Actual, [string]$Label)
    if ($Expected -ne $Actual) {
        throw "Expected '$Expected' but got '$Actual' ($Label)"
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Label)
    if (-not $Condition) {
        throw "Assertion failed: $Label"
    }
}

function Assert-Contains {
    param([string]$Haystack, [string]$Needle, [string]$Label)
    if ($Haystack -notlike "*$Needle*") {
        throw "Expected to contain '$Needle' in '$Haystack' ($Label)"
    }
}

# ── Test runner ──────────────────────────────────────────────────────────────

function Run-Test {
    param([string]$Name, [scriptblock]$Test)
    Write-Host -NoNewline "  $Name ... "
    try {
        & $Test
        $script:Passed++
        Write-Host 'PASS' -ForegroundColor Green
    }
    catch {
        $script:Failed++
        Write-Host "FAIL: $_" -ForegroundColor Red
    }
}

# ── Tests ────────────────────────────────────────────────────────────────────

Write-Host "`nSticky Note MCP Server Tests" -ForegroundColor Cyan
Write-Host ('=' * 50) -ForegroundColor Cyan

$proc = Start-McpServer
try {

    # ── Lifecycle ────────────────────────────────────────────────────────

    Write-Host "`n  Lifecycle" -ForegroundColor Yellow

    Run-Test 'initialize returns server info and capabilities' {
        $id = Send-Request $proc 'initialize' @{
            protocolVersion = '2025-06-18'
            capabilities    = @{}
            clientInfo      = @{ name = 'test-harness'; version = '1.0' }
        }
        $resp = Read-Response $proc
        Assert-Equal $id $resp.id 'response id'
        Assert-Equal '2025-06-18' $resp.result.protocolVersion 'protocol version'
        Assert-Equal 'stickynote-mcp' $resp.result.serverInfo.name 'server name'
        Assert-True ($null -ne $resp.result.capabilities.tools) 'tools capability present'
    }

    Run-Test 'notifications/initialized is accepted (no response)' {
        Send-Notification $proc 'notifications/initialized'
        # If this doesn't crash the server, the next request will succeed
    }

    Run-Test 'ping returns empty result' {
        $id = Send-Request $proc 'ping'
        $resp = Read-Response $proc
        Assert-Equal $id $resp.id 'response id'
        Assert-True ($null -ne $resp.result) 'result is not null'
    }

    # ── tools/list ───────────────────────────────────────────────────────

    Write-Host "`n  Tool discovery" -ForegroundColor Yellow

    Run-Test 'tools/list returns all 7 tools' {
        $id = Send-Request $proc 'tools/list'
        $resp = Read-Response $proc
        Assert-Equal 7 $resp.result.tools.Count 'tool count'
        $names = $resp.result.tools | ForEach-Object { $_.name } | Sort-Object
        Assert-Equal 'get,list,list-keys,load,remove,save,set' ($names -join ',') 'tool names'
    }

    Run-Test 'each tool has name, description, and inputSchema' {
        $id = Send-Request $proc 'tools/list'
        $resp = Read-Response $proc
        foreach ($tool in $resp.result.tools) {
            Assert-True ($tool.name.Length -gt 0) "tool has name"
            Assert-True ($tool.description.Length -gt 0) "$($tool.name) has description"
            Assert-Equal 'object' $tool.inputSchema.type "$($tool.name) schema type"
        }
    }

    # ── set / get / list / remove ────────────────────────────────────────

    Write-Host "`n  CRUD operations" -ForegroundColor Yellow

    Run-Test 'set creates a note' {
        $id = Send-Request $proc 'tools/call' @{ name = 'set'; arguments = @{ key = 'color'; value = 'blue' } }
        $resp = Read-Response $proc
        Assert-Contains $resp.result.content[0].text 'color' 'confirms key'
    }

    Run-Test 'get retrieves a note' {
        $id = Send-Request $proc 'tools/call' @{ name = 'get'; arguments = @{ key = 'color' } }
        $resp = Read-Response $proc
        Assert-Equal 'blue' $resp.result.content[0].text 'value matches'
    }

    Run-Test 'set overwrites existing key' {
        $id = Send-Request $proc 'tools/call' @{ name = 'set'; arguments = @{ key = 'color'; value = 'red' } }
        $resp = Read-Response $proc

        $id = Send-Request $proc 'tools/call' @{ name = 'get'; arguments = @{ key = 'color' } }
        $resp = Read-Response $proc
        Assert-Equal 'red' $resp.result.content[0].text 'overwritten value'
    }

    Run-Test 'list shows all notes' {
        # Add a second note
        Send-Request $proc 'tools/call' @{ name = 'set'; arguments = @{ key = 'animal'; value = 'cat' } }
        Read-Response $proc | Out-Null

        $id = Send-Request $proc 'tools/call' @{ name = 'list'; arguments = @{} }
        $resp = Read-Response $proc
        $text = $resp.result.content[0].text
        Assert-Contains $text 'color' 'lists color'
        Assert-Contains $text 'animal' 'lists animal'
    }

    Run-Test 'remove deletes a note' {
        $id = Send-Request $proc 'tools/call' @{ name = 'remove'; arguments = @{ key = 'animal' } }
        $resp = Read-Response $proc
        Assert-Contains $resp.result.content[0].text 'Removed' 'confirms removal'

        $id = Send-Request $proc 'tools/call' @{ name = 'get'; arguments = @{ key = 'animal' } }
        $resp = Read-Response $proc
        Assert-True ($resp.result.isError -eq $true) 'get after remove is error'
    }

    # ── Error handling ───────────────────────────────────────────────────

    Write-Host "`n  Error handling" -ForegroundColor Yellow

    Run-Test 'get nonexistent key returns isError' {
        $id = Send-Request $proc 'tools/call' @{ name = 'get'; arguments = @{ key = 'nope' } }
        $resp = Read-Response $proc
        Assert-True ($resp.result.isError -eq $true) 'isError is true'
        Assert-Contains $resp.result.content[0].text 'not found' 'error message'
    }

    Run-Test 'remove nonexistent key returns isError' {
        $id = Send-Request $proc 'tools/call' @{ name = 'remove'; arguments = @{ key = 'nope' } }
        $resp = Read-Response $proc
        Assert-True ($resp.result.isError -eq $true) 'isError is true'
    }

    Run-Test 'unknown tool returns JSON-RPC error' {
        $id = Send-Request $proc 'tools/call' @{ name = 'fakeTool'; arguments = @{} }
        $resp = Read-Response $proc
        Assert-Equal -32602 $resp.error.code 'error code'
        Assert-Contains $resp.error.message 'fakeTool' 'error names the tool'
    }

    Run-Test 'unknown method returns JSON-RPC method-not-found error' {
        $id = Send-Request $proc 'tools/bogus'
        $resp = Read-Response $proc
        Assert-Equal -32601 $resp.error.code 'error code'
    }

    # ── save / load ──────────────────────────────────────────────────────

    Write-Host "`n  Persistence (save/load)" -ForegroundColor Yellow

    $notesFile = Join-Path $script:TempDir 'notes.json'

    Run-Test 'save writes notes to disk' {
        $id = Send-Request $proc 'tools/call' @{ name = 'save'; arguments = @{ path = $notesFile } }
        $resp = Read-Response $proc
        Assert-Contains $resp.result.content[0].text 'Saved' 'confirms save'
        Assert-True (Test-Path $notesFile) 'file exists'

        $json = Get-Content $notesFile -Raw | ConvertFrom-Json
        Assert-Equal 'red' $json.color 'saved value matches'
    }

    Run-Test 'load restores notes from disk' {
        # Clear existing notes by removing the key we know about
        Send-Request $proc 'tools/call' @{ name = 'remove'; arguments = @{ key = 'color' } }
        Read-Response $proc | Out-Null

        # Verify it's gone
        $id = Send-Request $proc 'tools/call' @{ name = 'get'; arguments = @{ key = 'color' } }
        $resp = Read-Response $proc
        Assert-True ($resp.result.isError -eq $true) 'key gone before load'

        # Load from file
        $id = Send-Request $proc 'tools/call' @{ name = 'load'; arguments = @{ path = $notesFile } }
        $resp = Read-Response $proc
        Assert-Contains $resp.result.content[0].text 'Loaded' 'confirms load'

        # Key should be back
        $id = Send-Request $proc 'tools/call' @{ name = 'get'; arguments = @{ key = 'color' } }
        $resp = Read-Response $proc
        Assert-Equal 'red' $resp.result.content[0].text 'restored value'
    }

    Run-Test 'load merges with existing notes' {
        # Set a new key that isn't in the file
        Send-Request $proc 'tools/call' @{ name = 'set'; arguments = @{ key = 'extra'; value = 'yes' } }
        Read-Response $proc | Out-Null

        # Load — should keep 'extra' and restore file contents
        $id = Send-Request $proc 'tools/call' @{ name = 'load'; arguments = @{ path = $notesFile } }
        Read-Response $proc | Out-Null

        $id = Send-Request $proc 'tools/call' @{ name = 'list'; arguments = @{} }
        $resp = Read-Response $proc
        $text = $resp.result.content[0].text
        Assert-Contains $text 'color' 'file key present'
        Assert-Contains $text 'extra' 'pre-existing key preserved'
    }

    Run-Test 'load nonexistent file returns isError' {
        $id = Send-Request $proc 'tools/call' @{ name = 'load'; arguments = @{ path = 'C:/no/such/file.json' } }
        $resp = Read-Response $proc
        Assert-True ($resp.result.isError -eq $true) 'isError is true'
        Assert-Contains $resp.result.content[0].text 'not found' 'error message'
    }

    # ── list-keys ────────────────────────────────────────────────────────

    Write-Host "`n  list-keys" -ForegroundColor Yellow

    Run-Test 'list-keys returns all keys when no filter' {
        # At this point 'color' and 'extra' should exist from earlier tests
        $id = Send-Request $proc 'tools/call' @{ name = 'list-keys'; arguments = @{} }
        $resp = Read-Response $proc
        $text = $resp.result.content[0].text
        Assert-Contains $text 'color' 'has color'
    }

    Run-Test 'list-keys filters by substring' {
        Send-Request $proc 'tools/call' @{ name = 'set'; arguments = @{ key = 'db-host'; value = 'localhost' } }
        Read-Response $proc | Out-Null
        Send-Request $proc 'tools/call' @{ name = 'set'; arguments = @{ key = 'db-port'; value = '5432' } }
        Read-Response $proc | Out-Null
        Send-Request $proc 'tools/call' @{ name = 'set'; arguments = @{ key = 'app-name'; value = 'myapp' } }
        Read-Response $proc | Out-Null

        $id = Send-Request $proc 'tools/call' @{ name = 'list-keys'; arguments = @{ filter = 'db' } }
        $resp = Read-Response $proc
        $text = $resp.result.content[0].text
        Assert-Contains $text 'db-host' 'has db-host'
        Assert-Contains $text 'db-port' 'has db-port'
        Assert-True ($text -notlike '*app-name*') 'excludes app-name'
    }

    Run-Test 'list-keys filter is case-insensitive' {
        $id = Send-Request $proc 'tools/call' @{ name = 'list-keys'; arguments = @{ filter = 'DB' } }
        $resp = Read-Response $proc
        Assert-Contains $resp.result.content[0].text 'db-host' 'case-insensitive match'
    }

    Run-Test 'list-keys with no matches shows placeholder' {
        $id = Send-Request $proc 'tools/call' @{ name = 'list-keys'; arguments = @{ filter = 'zzz-no-match' } }
        $resp = Read-Response $proc
        Assert-Contains $resp.result.content[0].text 'no matching' 'placeholder text'
    }

    # ── list edge case ───────────────────────────────────────────────────

    Write-Host "`n  Edge cases" -ForegroundColor Yellow

    Run-Test 'list on empty store shows placeholder' {
        # Start a fresh server for this
        $proc2 = Start-McpServer
        try {
            Send-Request $proc2 'initialize' @{
                protocolVersion = '2025-06-18'; capabilities = @{}
                clientInfo = @{ name = 'test'; version = '1.0' }
            }
            Read-Response $proc2 | Out-Null
            Send-Notification $proc2 'notifications/initialized'

            $id = Send-Request $proc2 'tools/call' @{ name = 'list'; arguments = @{} }
            $resp = Read-Response $proc2
            Assert-Contains $resp.result.content[0].text 'no notes' 'empty placeholder'
        }
        finally { Stop-McpServer $proc2 }
    }

    Run-Test 'values with special characters round-trip correctly' {
        $special = 'line1\nline2 "quoted" & <html>'
        Send-Request $proc 'tools/call' @{ name = 'set'; arguments = @{ key = 'special'; value = $special } }
        Read-Response $proc | Out-Null

        $id = Send-Request $proc 'tools/call' @{ name = 'get'; arguments = @{ key = 'special' } }
        $resp = Read-Response $proc
        Assert-Equal $special $resp.result.content[0].text 'special chars preserved'
    }

} finally {
    Stop-McpServer $proc
    # Clean up temp files
    if (Test-Path $script:TempDir) {
        Remove-Item $script:TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ── Summary ──────────────────────────────────────────────────────────────────

Write-Host "`n$('=' * 50)" -ForegroundColor Cyan
$total = $script:Passed + $script:Failed
if ($script:Failed -eq 0) {
    Write-Host "All $total tests passed!" -ForegroundColor Green
}
else {
    Write-Host "$($script:Passed)/$total passed, $($script:Failed) failed." -ForegroundColor Red
}
Write-Host ''

exit $script:Failed
