# qark syntax checker: reads [{"name","text"}] as json on stdin, parses each text
# without running it, and prints [{"ok"} | {"ok":false,"line","col","msg"}] in order.
# with -serve [-idle seconds] it answers one json line per request line, and exits
# when stdin closes or when no request arrives for that many seconds.
param([switch]$serve, [int]$idle = 0)
$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding $false
[Console]::InputEncoding = $utf8
[Console]::OutputEncoding = $utf8

function Answer([string]$raw) {
    $files = ConvertFrom-Json -InputObject $raw
    $parts = foreach ($f in $files) {
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput([string]$f.text, [ref]$tokens, [ref]$errors)
        if ($errors -and $errors.Count -gt 0) {
            $e = $errors[0]
            ConvertTo-Json -Compress -Depth 4 -InputObject ([ordered]@{ ok = $false; line = $e.Extent.StartLineNumber; col = $e.Extent.StartColumnNumber; msg = [string]$e.Message })
        } else {
            '{"ok":true}'
        }
    }
    return '[' + ($parts -join ',') + ']'
}

if ($serve) {
    # Read each request with a timeout on the main thread. A System.Threading.Timer
    # callback cannot run a PowerShell script block (no runspace on the pool thread),
    # so exiting from a timer crashed pwsh with an unhandled .NET exception (0xe0434352).
    # A StreamReader over the raw stdin stream reads truly asynchronously;
    # [Console]::In.ReadLineAsync() is synchronous and would never time out.
    $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), $utf8)
    while ($true) {
        $pending = $reader.ReadLineAsync()
        if ($idle -gt 0) {
            if (-not $pending.Wait($idle * 1000)) { exit 0 }
        } else {
            [void]$pending.Wait()
        }
        $line = $pending.Result
        if ($null -eq $line) { break }
        if ($line.Trim()) {
            [Console]::Out.WriteLine((Answer $line))
            [Console]::Out.Flush()
        }
    }
} else {
    [Console]::Out.Write((Answer ([Console]::In.ReadToEnd())))
}
