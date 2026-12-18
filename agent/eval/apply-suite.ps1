# Deterministic checks of the write layer, through one warm ndjson worker and one mcp server.
# Each check prints ok or FAIL with the reply; the script exits 1 if any check failed.
param([string]$Qark = "")
$ErrorActionPreference = "Stop"
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not $Qark) { $Qark = Join-Path $repo "out\windows-x86_64\debug\bin\qark.exe" }
$root = Join-Path $env:TEMP ("qark-suite-" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory $root | Out-Null

$script:fail = 0
$script:count = 0
$script:drains = @()
function Check([string]$name, [bool]$ok, $detail) {
    $script:count++
    if ($ok) { Write-Host "ok   $name" }
    else {
        Write-Host "FAIL $name"
        Write-Host ("     " + ($detail | ConvertTo-Json -Compress -Depth 12))
        $script:fail++
    }
}

function Start-Worker([string[]]$argv) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Qark
    $psi.Arguments = ($argv -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $script:drains += $p.StandardError.ReadToEndAsync()
    $p.StandardInput.AutoFlush = $true
    return $p
}

function Read-Reply($proc, [string]$sent) {
    $task = $proc.StandardOutput.ReadLineAsync()
    if (-not $task.Wait(60000)) { throw "no reply within 60 s to: $sent" }
    return $task.Result
}

$w = Start-Worker @("--headless", "--stdio", "--root", "`"$root`"")
$script:id = 0
function Q([string]$op, $argsObj) {
    $script:id++
    $req = @{ id = $script:id; op = $op; args = $argsObj } | ConvertTo-Json -Compress -Depth 20
    $w.StandardInput.WriteLine($req)
    return ((Read-Reply $w $req) | ConvertFrom-Json)
}

$info = Q "session.info" @{}
Check "session.info is 0.3.1 at the root" ($info.ok -and $info.result.version -eq "0.3.1" -and ($info.result.features -contains "ast_symbol_edits") -and $info.result.root -like "*qark-suite-*") $info

$r = Q "apply" @{ path = "notes/a.txt"; text = "alpha`n" }
Check "single file create" ($r.ok -and $r.result.created -eq 1 -and $r.result.files[0].status -eq "created") $r
$sha_a = $r.result.files[0].sha256
$disk = (Get-FileHash -Algorithm SHA256 (Join-Path $root "notes\a.txt")).Hash.ToLower()
Check "receipt sha256 matches disk" ($disk -eq $sha_a) @{ disk = $disk; receipt = $sha_a }

$r = Q "apply" @{ path = "notes/a.txt"; text = "alpha`n" }
Check "same request again is unchanged" ($r.ok -and $r.result.unchanged -eq 1) $r

$r = Q "apply" @{ path = "notes/a.txt"; text = "beta`n" }
Check "create over different content is a conflict" ((-not $r.ok) -and $r.error.code -eq "conflict" -and $r.error.files[0].reason -eq "exists" -and $r.error.files[0].current_sha256 -eq $sha_a) $r

$r = Q "apply" @{ path = "notes/a.txt"; text = "beta`n"; mode = "replace"; expect = ("0" * 64) }
Check "stale expect is refused" ((-not $r.ok) -and $r.error.files[0].reason -eq "stale") $r

$rd = Q "read" @{ path = "notes/a.txt" }
Check "read returns text and sha256" ($rd.ok -and $rd.result.files[0].text -eq "alpha`n" -and $rd.result.files[0].sha256 -eq $sha_a) $rd

$r = Q "apply" @{ path = "notes/a.txt"; text = "beta`n"; mode = "replace"; expect = $sha_a }
Check "replace with the read sha256" ($r.ok -and $r.result.replaced -eq 1 -and $r.result.files[0].prev_sha256 -eq $sha_a) $r

$code = "def total(xs):`n    s = 0`n    for x in xs:`n        s = s + x`n    return s`n`n`ndef count(xs):`n    return len(xs)`n"
$r = Q "apply" @{ path = "src/calc.py"; text = $code }
Check "python file passes its check" ($r.ok -and $r.result.files[0].check -eq "ok") $r

$r = Q "apply" @{ path = "src/calc.py"; edits = @(@{ find = "s = s + x"; replace = "s += x" }) }
Check "exact find/replace edit" ($r.ok -and $r.result.replaced -eq 1) $r
$r = Q "apply" @{ path = "src/calc.py"; edits = @(@{ find = "return"; replace = "yield" }) }
Check "ambiguous find names its lines" ((-not $r.ok) -and $r.error.code -eq "edit_ambiguous" -and $r.error.message -like "*lines 5 9*") $r
$r = Q "apply" @{ path = "src/calc.py"; edits = @(@{ find = "  for x in xs:`n      s += x"; replace = "x" }) }
Check "near miss points at the first line" ((-not $r.ok) -and $r.error.code -eq "edit_not_found" -and $r.error.line -eq 3) $r
$r = Q "apply" @{ path = "src/calc.py"; edits = @(@{ find = "s  += x"; replace = "s = s + x" }) }
Check "an extra space still names the line" ((-not $r.ok) -and $r.error.code -eq "edit_not_found" -and $r.error.line -eq 4 -and $r.error.message -like "*extra spaces*") $r
$r = Q "apply" @{ path = "src/calc.py"; edits = @(@{ lines = @(8, 9); with = @("def count(xs):", "    return sum(1 for _ in xs)") }, @{ insert_after = 0; with = "`"`"`"Small math helpers.`"`"`"" }) }
Check "line range and insert edits" ($r.ok -and $r.result.files[0].check -eq "ok") $r
$r = Q "apply" @{ path = "src/calc.py"; edits = @(@{ ex = "%s/xs/items/g" }, @{ keys = "Gdd" }) }
Check "an edit that breaks the syntax is refused" ((-not $r.ok) -and $r.error.code -eq "check_failed" -and ($r.error.files[0].check_message -like "*EOF*" -or $r.error.files[0].check_message -like "*indented block*")) $r
$r = Q "apply" @{ path = "src/calc.py"; edits = @(@{ ex = "%s/xs/items/g" }, @{ keys = "ggdd" }) }
Check "vim ex and keys edits" ($r.ok) $r
$now = [System.IO.File]::ReadAllText((Join-Path $root "src\calc.py"))
Check "edits produced the expected file" ($now.StartsWith("def total(items):") -and $now.Contains("s += x") -and $now.Contains("return sum(1 for _ in items)")) @{ text = $now }
$r = Q "apply" @{ path = "src/calc.py"; edits = @(@{ ex = "w C:\escape.txt" }) }
Check "ex write is refused inside an edit" ((-not $r.ok) -and $r.error.code -eq "edit_ex") $r
$r = Q "apply" @{ path = "src/calc.py"; edits = @(@{ keys = ":e C:\Windows\win.ini<CR>" }) }
Check "keys cannot reach :e" ((-not $r.ok) -or ((Get-Content -Raw (Join-Path $root "src\calc.py")) -notlike "*fonts*")) $r

$r = Q "apply" @{ path = "count.txt"; text = "ab`n" }
$r = Q "apply" @{ path = "count.txt"; edits = @(@{ keys = "3ix<Esc>" }) }
$countText = [System.IO.File]::ReadAllText((Join-Path $root "count.txt"))
Check "a count repeats the insert" ($r.ok -and $countText -eq "xxxab`n") @{ text = $countText }
$r = Q "apply" @{ path = "count.txt"; edits = @(@{ keys = "10001x" }) }
$afterHuge = [System.IO.File]::ReadAllText((Join-Path $root "count.txt"))
Check "a count above 10000 is refused" ((-not $r.ok) -and $r.error.code -eq "edit_count" -and $afterHuge -eq $countText) $r

$gate = "param([string]`$Path)`n`$t = Get-Content -Raw -LiteralPath `$Path`nif (`$t -match 'BAD') { [Console]::Error.WriteLine('rejected'); exit 1 }`nexit 0`n"
$r = Q "apply" @{ path = "gate.ps1"; text = $gate }
Check "the project gate script is accepted" ($r.ok) $r
New-Item -ItemType Directory -Force -Path (Join-Path $root ".qark") | Out-Null
@{ dat = @("powershell", "-NoProfile", "-File", "gate.ps1") } | ConvertTo-Json | Set-Content -Encoding utf8 (Join-Path $root ".qark\checks.json")
$r = Q "apply" @{ path = "sample.dat"; text = "BAD`n" }
Check "a project checker can refuse a write" ((-not $r.ok) -and $r.error.code -eq "check_failed" -and -not (Test-Path (Join-Path $root "sample.dat"))) $r
$r = Q "apply" @{ path = "sample.dat"; text = "ok`n" }
Check "a project checker can accept a write" ($r.ok -and $r.result.files[0].check -eq "ok" -and $r.result.files[0].lang -eq "dat") $r
$gateRoot = "param([string]`$Root)`n`$p = Join-Path `$Root 'staged.mach'`n`$t = ''`nif (Test-Path -LiteralPath `$p) { `$t = Get-Content -Raw -LiteralPath `$p }`nif (`$t -match 'BAD') { [Console]::Error.WriteLine('rejected'); exit 1 }`nexit 0`n"
$r = Q "apply" @{ path = "gate-root.ps1"; text = $gateRoot }
Check "the staged gate script is accepted" ($r.ok) $r
$utf8 = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText((Join-Path $root ".qark\checks.json"), '{"dat":["powershell","-NoProfile","-File","gate.ps1"],"mach":["powershell","-NoProfile","-File","gate-root.ps1","{root}"]}', $utf8)
$r = Q "apply" @{ path = "staged.mach"; text = "# OLD`n"; mode = "upsert" }
Check "a root checker accepts a write" ($r.ok -and ([System.IO.File]::ReadAllText((Join-Path $root "staged.mach")) -eq "# OLD`n")) $r
$r = Q "apply" @{ path = "staged.mach"; text = "# BAD`n"; mode = "upsert" }
$stagedNow = [System.IO.File]::ReadAllText((Join-Path $root "staged.mach"))
Check "a root checker restores the previous file" ((-not $r.ok) -and $r.error.code -eq "check_failed" -and $stagedNow -eq "# OLD`n") $r
$r = Q "apply" @{ path = "staged.mach"; text = "# NEW`n"; mode = "upsert" }
Check "a root checker then publishes the new bytes" ($r.ok -and ([System.IO.File]::ReadAllText((Join-Path $root "staged.mach")) -eq "# NEW`n")) $r

$r = Q "apply" @{ files = @(@{ path = "ok.py"; text = "print(1)`n" }, @{ path = "bad.py"; text = "def f(:`n    pass`n" }) }
Check "a failed check writes nothing" ((-not $r.ok) -and $r.error.code -eq "check_failed" -and $r.error.files[0].path -eq "bad.py" -and $r.error.files[0].line -eq 1 -and -not (Test-Path (Join-Path $root "ok.py"))) $r
$r = Q "apply" @{ files = @(@{ path = "bad.js"; text = "function f( {`n}`n" }, @{ path = "bad.ps1"; text = "function f {`n" }, @{ path = "bad.json"; text = "{`"a`": [1,}`n" }) }
Check "node, powershell, and json failures all report" ((-not $r.ok) -and $r.error.files.Count -eq 3) $r

foreach ($bad in @(@("../x.txt", "path_dots"), @("C:\Windows\x.txt", "path_absolute"), @("logs/NUL.txt", "path_reserved"), @(".git/hooks/pre-commit", "path_internal"), @("a/b:c.txt", "path_char"), @("x/name.", "path_trailing"))) {
    $r = Q "apply" @{ path = $bad[0]; text = "x" }
    Check ("refuses " + $bad[0]) ((-not $r.ok) -and $r.error.code -eq $bad[1]) $r
}

$r = Q "apply" @{ files = @(@{ each = @("a", "b"); path = "same.txt"; text = "x" }) }
Check "each with a fixed path is refused" ((-not $r.ok) -and $r.error.code -eq "spec_each_path") $r
$r = Q "apply" @{ files = @(@{ path = "Dup.txt"; text = "a" }, @{ path = "dup.txt"; text = "b" }) }
Check "paths that differ only by case are a duplicate" ((-not $r.ok) -and $r.error.code -eq "duplicate_path") $r
$r = Q "apply" @{ vars = @{ k = "v" }; files = @(@{ path = "brace.py"; tmpl = "D = \{{'k': {{k|py}}}}`nprint(D)`n" }) }
Check "escaped braces stay literal" ($r.ok -and ([System.IO.File]::ReadAllText((Join-Path $root "brace.py")) -eq "D = {{'k': `"v`"}}`nprint(D)`n")) $r
$r = Q "apply" @{ vars = @{ cols = @("a") }; files = @(@{ path = "code.py"; tmpl = "n = {{len(cols)}}`n" }) }
Check "code inside a tag is tmpl_code" ((-not $r.ok) -and $r.error.code -eq "tmpl_code") $r
$r = Q "apply" @{ vars = @{ name = "x" }; files = @(@{ path = "t.txt"; tmpl = "line one`n{{nmae}}`n" }) }
Check "unknown template variable names its line" ((-not $r.ok) -and $r.error.code -eq "tmpl_var" -and $r.error.line -eq 2 -and $r.error.message -like "*visible here: name*") $r
$r = Q "apply" @{ files = @(@{ path = "t.txt"; template = "no/such" }) }
Check "unknown template name" ((-not $r.ok) -and $r.error.code -eq "tmpl_unknown") $r

$d = Q "template.define" @{ name = "greet.py"; text = "print({{who|py}})`n"; description = "print a greeting" }
Check "define a session template" ($d.ok -and $d.result.vars[0] -eq "who") $d
$r = Q "apply" @{ files = @(@{ each = @(@{ who = "Ada" }, @{ who = "it's Bob" }); path = "hi/{{who|snake}}.py"; template = "greet.py" }) }
Check "fan a session template out" ($r.ok -and $r.result.created -eq 2 -and $r.result.files[1].path -eq "hi/it_s_bob.py") $r
$t = Q "template.list" @{}
Check "template.list shows session and builtin templates" ($t.ok -and ($t.result.templates | Where-Object { $_.name -eq "greet.py" }) -and ($t.result.templates | Where-Object { $_.name -eq "py/script" }) -and (($t.result.templates | Where-Object { $_.name -eq "js/script" }).description -like "*--name value flags*")) $t
$d = Q "template.define" @{ name = "row.py"; path = "gen/{{who|snake}}.py"; text = "print({{who|py}})`n" }
Check "define a macro with a path pattern" ($d.ok) $d
$r = Q "apply" @{ expand = "@row.py`nwho`nAda`nit's Bob`n" }
$ada = ""
$bob = ""
if (Test-Path (Join-Path $root "gen\ada.py")) { $ada = [System.IO.File]::ReadAllText((Join-Path $root "gen\ada.py")) }
if (Test-Path (Join-Path $root "gen\it_s_bob.py")) { $bob = [System.IO.File]::ReadAllText((Join-Path $root "gen\it_s_bob.py")) }
Check "a macro table expands to one file per row" ($r.ok -and $r.result.created -eq 2 -and $ada -eq "print(`"Ada`")`n" -and $bob -eq "print(`"it's Bob`")`n") @{ ada = $ada; bob = $bob; reply = $r }
$again = Q "apply" @{ expand = "@row.py`nwho`nAda`nit's Bob`n" }
Check "the same table again is unchanged" ($again.ok -and $again.result.unchanged -eq 2) $again
$bad = Q "apply" @{ expand = "@row.py`nwho|city`nAda`n" }
Check "a short row is expand_row and writes nothing" ((-not $bad.ok) -and $bad.error.code -eq "expand_row" -and $bad.error.line -eq 3 -and ([System.IO.File]::ReadAllText((Join-Path $root "gen\ada.py")) -eq $ada)) $bad
$r = Q "apply" @{ expand = "@row.py`npath|who`ncustom/a.py|Cara`n" }
$cara = ""
if (Test-Path (Join-Path $root "custom\a.py")) { $cara = [System.IO.File]::ReadAllText((Join-Path $root "custom\a.py")) }
Check "a path column wins over the pattern" ($r.ok -and $cara -eq "print(`"Cara`")`n" -and -not (Test-Path (Join-Path $root "gen\cara.py"))) @{ cara = $cara; reply = $r }
$d = Q "template.define" @{ name = "bundle.txt"; path = "bundle.txt"; text = "{{#each rows}}{{name}} {{n}}`n{{/each}}" }
$r = Q "apply" @{ expand = "@bundle.txt`nname|n`nusers|3`norders|2`n" }
$bundle = ""
if (Test-Path (Join-Path $root "bundle.txt")) { $bundle = [System.IO.File]::ReadAllText((Join-Path $root "bundle.txt")) }
Check "a fixed path gathers every row into one file" ($r.ok -and $r.result.created -eq 1 -and $bundle -eq "users 3`norders 2`n") @{ bundle = $bundle; reply = $r }
$rn = Q "template.render" @{ template = "py/script"; vars = @{ description = "demo"; body = "print(args.name)"; args = @(@{ name = "name"; help = "who" }) } }
Check "render the builtin py/script" ($rn.ok -and $rn.result.text -like "*parser.add_argument(`"--name`", help=`"who`")*print(args.name)*") $rn

$r = Q "apply" @{ job = "j1"; files = @(@{ path = "a.py"; text = "print('a')`n" }, @{ path = "b.py"; text = "print('b')`n" }) }
Check "job writes a manifest" ($r.ok -and $r.result.manifest -eq "jobs/j1/manifest.json" -and $r.result.created -eq 3) $r
$r = Q "apply" @{ job = "j1"; prune = $true; files = @(@{ path = "a.py"; text = "print('a')`n" }) }
Check "prune deletes what the new spec dropped" ($r.ok -and $r.result.deleted -eq 1 -and $r.result.replaced -eq 1 -and -not (Test-Path (Join-Path $root "jobs\j1\b.py"))) $r
$v = Q "job.verify" @{ dir = "jobs/j1" }
Check "job.verify passes" ($v.ok -and $v.result.ok -and $v.result.clean) $v
Set-Content -NoNewline -Path (Join-Path $root "jobs\j1\a.py") -Value "tampered"
$v = Q "job.verify" @{ dir = "jobs/j1" }
Check "job.verify catches a changed file" ($v.ok -and (-not $v.result.ok) -and $v.result.files[0].reason -like "sha256 differs*") $v

$r = Q "apply" @{ path = "notes/a.txt"; delete = $true }
Check "delete" ($r.ok -and $r.result.deleted -eq 1 -and -not (Test-Path (Join-Path $root "notes\a.txt"))) $r
$r = Q "apply" @{ path = "notes/a.txt"; delete = $true }
Check "delete of a missing file is a conflict" ((-not $r.ok) -and $r.error.files[0].reason -eq "missing") $r

$r = Q "apply" @{ dry_run = $true; preview = $true; files = @(@{ path = "p.py"; template = "py/script"; with = @{ description = "x" } }) }
Check "dry run previews without writing" ($r.ok -and $r.result.ready -and $r.result.files[0].status -eq "would_create" -and $r.result.files[0].text -like "#!/usr/bin/env python3*" -and -not (Test-Path (Join-Path $root "p.py"))) $r

$ls = Q "read" @{ path = "." }
Check "read lists the root" ($ls.ok -and ($ls.result.files[0].entries | Where-Object { $_.name -eq "src" -and $_.kind -eq "dir" })) $ls

# search, outline, and the regex/scoped/anchored edit forms
$r = Q "search" @{ pattern = "s += x"; glob = "src/*.py" }
Check "search finds literal matches with the file sha256" ($r.ok -and $r.result.files[0].path -eq "src/calc.py" -and $r.result.files[0].sha256.Length -eq 64 -and $r.result.files[0].matches[0].line -gt 0) $r
$r = Q "search" @{ pattern = "^def "; regex = $true; glob = "*.py" }
Check "search regex over a basename glob" ($r.ok -and ($r.result.files | Where-Object { $_.path -eq "src/calc.py" -and $_.matches.Count -ge 2 })) $r
$r = Q "search" @{ glob = "src/**" }
Check "search without a pattern lists files" ($r.ok -and ($r.result.paths -contains "src/calc.py")) $r
$rd = Q "read" @{ path = "src/calc.py"; outline = $true; content = $false }
Check "read outline lists function symbols" ($rd.ok -and (-not $rd.result.files[0].text) -and ($rd.result.files[0].symbols | Where-Object { $_.name -eq "total" -and $_.kind -eq "function" })) $rd

$r = Q "apply" @{ path = "regex.txt"; text = "alpha(1) beta(2) gamma(3)`n" }
$r = Q "apply" @{ path = "regex.txt"; edits = @(@{ find_re = "(\w+)\((\d)\)"; replace = "\2:\1"; count = 3 }) }
Check "find_re expands captures and count" ($r.ok -and ([System.IO.File]::ReadAllText((Join-Path $root "regex.txt")) -eq "1:alpha 2:beta 3:gamma`n")) @{ r = $r; text = [System.IO.File]::ReadAllText((Join-Path $root "regex.txt")) }
$r = Q "apply" @{ path = "regex.txt"; edits = @(@{ find_re = "\d:(\w+)"; replace = "<\1>"; occurrence = -1 }) }
Check "find_re occurrence counts back" ($r.ok -and ([System.IO.File]::ReadAllText((Join-Path $root "regex.txt")) -eq "1:alpha 2:beta <gamma>`n")) $r
$r = Q "apply" @{ path = "regex.txt"; edits = @(@{ find_re = "\w+"; replace = "X"; within = "1:alpha"; all = $true }) }
Check "within scopes an edit to a span" ($r.ok -and ([System.IO.File]::ReadAllText((Join-Path $root "regex.txt")) -eq "X:X 2:beta <gamma>`n")) @{ text = [System.IO.File]::ReadAllText((Join-Path $root "regex.txt")) }
$r = Q "apply" @{ path = "regex.txt"; edits = @(@{ find = "X" }) }
Check "ambiguous find still refuses" ((-not $r.ok) -and $r.error.code -eq "edit_ambiguous") $r

$r = Q "apply" @{ path = "anchor.txt"; text = "one`ntwo`nthree`n" }
$r = Q "apply" @{ path = "anchor.txt"; edits = @(@{ insert_after = @{ find = "two" }; with = "after-two" }, @{ insert_before = @{ find_re = "^thr" }; with = "before-three" }) }
Check "find and find_re anchors insert on the right lines" ($r.ok -and ([System.IO.File]::ReadAllText((Join-Path $root "anchor.txt")) -eq "one`ntwo`nafter-two`nbefore-three`nthree`n")) @{ text = [System.IO.File]::ReadAllText((Join-Path $root "anchor.txt")) }
$r = Q "apply" @{ path = "anchor.txt"; edits = @(@{ insert_after = @{ find_re = "^three" } }) }
Check "an insert without with is refused" ((-not $r.ok) -and $r.error.code -eq "edit_bad") $r

$r = Q "apply" @{ path = "mv-src.txt"; text = "payload`n" }
$mvsha = $r.result.files[0].sha256
$r = Q "apply" @{ files = @(@{ path = "mv-dst.txt"; move = "mv-src.txt"; expect = ("0" * 64) }) }
Check "move with a stale expect is refused" ((-not $r.ok) -and $r.error.code -eq "stale" -and (Test-Path (Join-Path $root "mv-src.txt")) -and -not (Test-Path (Join-Path $root "mv-dst.txt"))) $r
$r = Q "apply" @{ files = @(@{ path = "mv-dst.txt"; move = "mv-src.txt"; expect = $mvsha }) }
Check "move renames atomically" ($r.ok -and $r.result.created -eq 1 -and $r.result.deleted -eq 1 -and -not (Test-Path (Join-Path $root "mv-src.txt")) -and ([System.IO.File]::ReadAllText((Join-Path $root "mv-dst.txt")) -eq "payload`n")) $r
$r = Q "apply" @{ files = @(@{ path = "mv-src.txt"; move = "mv-src.txt" }) }
Check "move onto itself is refused" ((-not $r.ok) -and $r.error.code -eq "move_same") $r

$r = Q "apply" @{ diff = $true; files = @(@{ path = "regex.txt"; edits = @(@{ find = "<gamma>"; replace = "4:gamma" }) }) }
Check "diff receipts carry unified hunks" ($r.ok -and $r.result.files[0].diff -like "*@@*" -and $r.result.files[0].diff -like "*<gamma>*" -and $r.result.files[0].diff -like "*4:gamma*") $r
$r = Q "apply" @{ dry_run = $true; diff = $true; files = @(@{ path = "anchor.txt"; delete = $true }) }
Check "dry run diff previews a delete" ($r.ok -and $r.result.files[0].status -eq "would_delete" -and $r.result.files[0].diff -like "*-one*") $r


# line endings never need to match the file's
[System.IO.File]::WriteAllText((Join-Path $root "eol.txt"), "alpha`r`nbeta`r`ngamma`r`n")
$r = Q "apply" @{ files = @(@{ path = "eol.txt"; edits = @(@{ find = "beta`ngamma"; replace = "B`nG" }) }) }
Check "lf find matches a crlf file with a note" ($r.ok -and $r.result.files[0].status -eq "replaced" -and ($r.result.files[0].notes -match "normalized")) $r
$disk = [System.IO.File]::ReadAllText((Join-Path $root "eol.txt"))
Check "crlf endings preserved in output" ($disk -eq "alpha`r`nB`r`nG`r`n") $disk
$r = Q "apply" @{ files = @(@{ path = "eol.txt"; edits = @(@{ find = "G"; replace = "GG"; within = "B`nG" }, @{ insert_after = "B"; with = "mid`n" }) }) }
Check "within scope and anchor normalize too" ($r.ok -and $r.result.files[0].status -eq "replaced") $r
$disk = [System.IO.File]::ReadAllText((Join-Path $root "eol.txt"))
Check "anchor insert keeps crlf" ($disk -eq "alpha`r`nB`r`nmid`r`nGG`r`n") $disk

# unchanged explains itself
$r = Q "apply" @{ files = @(@{ path = "eol.txt"; edits = @(@{ find = "GG"; replace = "GG" }) }) }
Check "no-op edit reports no_change" ($r.ok -and $r.result.files[0].status -eq "unchanged" -and $r.result.files[0].reason -eq "no_change") $r
$r = Q "apply" @{ path = "same.txt"; mode = "upsert"; text = "x`n" }
$r = Q "apply" @{ path = "same.txt"; mode = "upsert"; text = "x`n" }
Check "same bytes report same_content" ($r.ok -and $r.result.files[0].status -eq "unchanged" -and $r.result.files[0].reason -eq "same_content") $r

# unrecognized keys warn instead of vanishing; safety-critical typos fail closed
$r = Q "apply" @{ files = @(@{ path = "warn.txt"; mode = "upsert"; text = "w`n"; extra_note = "0" }) }
Check "unknown file key warns in notes" ($r.ok -and ($r.result.files[0].notes -match "extra_note")) $r
$rTypo = Q "apply" @{ path = "warn.txt"; mode = "upsert"; text = "w`n"; expct = "0" }
Check "R10: safety-critical typo expct fails closed with spec_unknown_key" ((-not $rTypo.ok) -and $rTypo.error.code -eq "spec_unknown_key") $rTypo
$r = Q "apply" @{ path = "warn2.txt"; mode = "upsert"; text = "w`n"; bogus = 1 }
Check "unknown top-level key warns" ($r.ok -and ($r.result.warnings -match "bogus")) $r
$r = Q "apply" @{ path = "warn3.txt"; mode = "upsert"; text = "y`n" }
$r = Q "apply" @{ files = @(@{ path = "warn3.txt"; edits = @(@{ find = "y"; replace = "z"; relpace = "q" }) }) }
Check "unknown edit key warns in notes" ($r.ok -and ($r.result.files[0].notes -match "relpace")) $r

# near misses name the line and column
[System.IO.File]::WriteAllText((Join-Path $root "nm.txt"), "hello world`nbye`n")
$r = Q "apply" @{ files = @(@{ path = "nm.txt"; edits = @(@{ find = "hello worlD`nbye"; replace = "z" }) }) }
Check "near miss names line and column" ((-not $r.ok) -and $r.error.code -eq "edit_not_found" -and $r.error.line -eq 1 -and $r.error.message -match "column 11") $r

# find_re names the crlf fix
$r = Q "apply" @{ files = @(@{ path = "eol.txt"; edits = @(@{ find_re = "alpha\nB"; replace = "z" }) }) }
Check "find_re failure suggests crlf" ((-not $r.ok) -and $r.error.code -eq "edit_not_found" -and $r.error.message -match "CRLF") $r

# symbol-scoped read, symbol-scoped edits, and single-pass ex %s/.../.../g
$rds = Q "read" @{ path = "src/calc.py"; symbol = "total" }
Check "read symbol returns only that symbol's span" ($rds.ok -and $rds.result.files[0].symbol -eq "total" -and $rds.result.files[0].first_line -eq 1 -and $rds.result.files[0].text.StartsWith("def total(items):") -and (-not $rds.result.files[0].text.Contains("def count"))) $rds
$r = Q "apply" @{ path = "src/calc.py"; edits = @(@{ within = @{ symbol = "total" }; ex = "%s/\bs\b/acc/g" }, @{ symbol = "count"; with = "def count(items):`n    return len(items)" }) }
$calcAfter = [System.IO.File]::ReadAllText((Join-Path $root "src\calc.py"))
Check "symbol-scoped ex and symbol replacement" ($r.ok -and $calcAfter.Contains("acc += x") -and $calcAfter.Contains("return len(items)")) @{ r = $r; text = $calcAfter }
$r = Q "apply" @{ path = "exsub.txt"; mode = "upsert"; text = "sandbox a a a`n" }
$r = Q "apply" @{ path = "exsub.txt"; edits = @(@{ ex = "%s/sandbox/verified sandbox/g" }, @{ ex = "%s/\ba\b/b/g" }) }
$exsub = [System.IO.File]::ReadAllText((Join-Path $root "exsub.txt"))
Check "ex /g does not re-match replacement and replaces 3+ hits" ($r.ok -and $exsub -eq "verified sandbox b b b`n") @{ r = $r; text = $exsub }

# read fold view and multi-symbol spans
$rfold = Q "read" @{ path = "src/calc.py"; fold = $true; symbols = @("count") }
Check "read fold folds function bodies and keeps requested symbols expanded" ($rfold.ok -and $rfold.result.files[0].folded -eq $true -and $rfold.result.files[0].text.Contains("folded: total]") -and $rfold.result.files[0].text.Contains("return len(items)")) $rfold
$rmulti = Q "read" @{ path = "src/calc.py"; symbols = @("total", "count") }
Check "read symbols returns multiple symbol spans" ($rmulti.ok -and $rmulti.result.files[0].spans.Count -eq 2 -and $rmulti.result.files[0].spans[0].symbol -eq "total" -and $rmulti.result.files[0].spans[1].symbol -eq "count") $rmulti

# workspace-wide glob refactor and atomic undo
$r = Q "apply" @{ files = @(
    @{ path = "pkg/m1.py"; mode = "upsert"; text = "def legacy_call(x):`n    return x + 1`n" },
    @{ path = "pkg/m2.py"; mode = "upsert"; text = "from pkg.m1 import legacy_call`nval = legacy_call(5)`n" },
    @{ path = "pkg/m3.py"; mode = "upsert"; text = "unrelated = 42`n" }
)}
$rglob = Q "apply" @{ glob = "pkg/*.py"; edits = @(@{ find = "legacy_call"; replace = "modern_call"; all = $true }) }
$m1After = [System.IO.File]::ReadAllText((Join-Path $root "pkg\m1.py"))
$m2After = [System.IO.File]::ReadAllText((Join-Path $root "pkg\m2.py"))
Check "glob apply edits only matching files across workspace" ($rglob.ok -and $rglob.result.replaced -eq 2 -and $m1After.Contains("def modern_call") -and $m2After.Contains("modern_call(5)")) $rglob

$rundo = Q "undo" @{}
$m1Reverted = [System.IO.File]::ReadAllText((Join-Path $root "pkg\m1.py"))
$m2Reverted = [System.IO.File]::ReadAllText((Join-Path $root "pkg\m2.py"))
Check "undo atomically reverts the latest multi-file transaction" ($rundo.ok -and $rundo.result.reverted_txn -eq $rglob.result.txn -and $m1Reverted.Contains("def legacy_call") -and $m2Reverted.Contains("legacy_call(5)")) $rundo

$rtxn = Q "apply" @{ path = "pkg/m3.py"; mode = "replace"; text = "unrelated = 99`n" }
[System.IO.File]::WriteAllText((Join-Path $root "pkg\m3.py"), "concurrent edit`n")
$rstaleUndo = Q "undo" @{ txn = $rtxn.result.txn }
Check "undo refuses when a file was modified after the transaction" ((-not $rstaleUndo.ok) -and $rstaleUndo.error.code -eq "conflict") $rstaleUndo

# search reports enclosing symbol on matches
$rsymSearch = Q "search" @{ pattern = "return len"; path = "src/calc.py" }
Check "search match reports enclosing symbol" ($rsymSearch.ok -and $rsymSearch.result.files[0].matches[0].symbol -eq "count") $rsymSearch

# auto_indent on insert_before and insert_after
$rind = Q "apply" @{
    path = "src/calc.py"; dry_run = $true; preview = $true;
    edits = @(
        @{ insert_before = "return len(items)"; auto_indent = $true; with = "n = len(items)`nm = n" }
    )
}
Check "insert_before with auto_indent matches anchor indentation" ($rind.ok -and $rind.result.files[0].text.Contains("    n = len(items)`n    m = n`n    return len(items)")) $rind

# multi-step undo stack and undo list
$ru1 = Q "apply" @{ path = "pkg/u_multi.py"; mode = "upsert"; text = "v = 1`n" }
$ru2 = Q "apply" @{ path = "pkg/u_multi.py"; edits = @(@{ find = "v = 1"; with = "v = 2" }) }
$ru3 = Q "apply" @{ path = "pkg/u_multi.py"; edits = @(@{ find = "v = 2"; with = "v = 3" }) }
$rulist = Q "undo" @{ list = $true }
Check "undo list returns transaction stack with prev_txn" ($rulist.ok -and $rulist.result.count -ge 2 -and $rulist.result.txns[0].txn -eq $ru3.result.txn -and $rulist.result.txns[0].prev_txn -eq $ru2.result.txn) $rulist
$rundoA = Q "undo" @{}
$rundoB = Q "undo" @{}
$rmultiRead = Q "read" @{ path = "pkg/u_multi.py" }
Check "consecutive undo calls walk back through transaction history" ($rundoA.ok -and $rundoB.ok -and $rmultiRead.result.files[0].text -eq "v = 1`n") $rmultiRead

# 1. AST-aware symbol edits (body, signature, rename, and Python trailing top-level code boundary)
$astSrc = "@trace`ndef compute(x):`n    return x + 1`n`ndef helper(y):`n    return y * 2`n`nif __name__ == '__main__':`n    print(compute(10))`n"
$rAst0 = Q "apply" @{ path = "pkg/ast_demo.py"; mode = "upsert"; text = $astSrc; check = $false }
$rAstRead = Q "read" @{ path = "pkg/ast_demo.py"; symbol = "helper" }
Check "AST-aware Python symbol boundary stops before top-level if __name__" ($rAstRead.ok -and (-not $rAstRead.result.files[0].text.Contains("__name__"))) $rAstRead
$rAstBody = Q "apply" @{ path = "pkg/ast_demo.py"; check = $false; edits = @(
    @{ symbol = "compute"; body = "step = x + 10`nreturn step" }
)}
$rAstSig = Q "apply" @{ path = "pkg/ast_demo.py"; check = $false; edits = @(
    @{ symbol = "compute"; signature = "def compute(x, bonus=0):" }
)}
$rAstRen = Q "apply" @{ path = "pkg/ast_demo.py"; check = $false; edits = @(
    @{ symbol = "compute"; rename = "compute_v2" }
)}
$astAfter = [System.IO.File]::ReadAllText((Join-Path $root "pkg\ast_demo.py"))
Check "AST-aware symbol body, signature, and rename edits preserve decorators and trailing code" ($rAstBody.ok -and $rAstSig.ok -and $rAstRen.ok -and $astAfter.Contains("@trace`ndef compute_v2(x, bonus=0):`n    step = x + 10`n    return step") -and $astAfter.Contains("if __name__ == '__main__':")) @{ text = $astAfter; sig = $rAstSig }

# 2. Enforced method and line scope contracts
$rContractBadSym = Q "apply" @{
    path = "pkg/ast_demo.py"; check = $false;
    contract = @{ symbols = @("compute_v2"); preserve_signatures = $true };
    edits = @(@{ find = "return y * 2"; with = "return y * 3" })
}
Check "scope contract refuses edit outside permitted symbols" ((-not $rContractBadSym.ok) -and $rContractBadSym.error.code -eq "contract_violation") $rContractBadSym
$rContractBadSig = Q "apply" @{
    path = "pkg/ast_demo.py"; check = $false;
    contract = @{ symbols = @("compute_v2"); preserve_signatures = $true };
    edits = @(@{ symbol = "compute_v2"; signature = "def compute_v2(x):" })
}
Check "scope contract with preserve_signatures refuses signature change" ((-not $rContractBadSig.ok) -and $rContractBadSig.error.code -eq "contract_violation") $rContractBadSig
$rContractOk = Q "apply" @{
    path = "pkg/ast_demo.py"; check = $false;
    contract = @{ symbols = @("compute_v2"); preserve_signatures = $true; max_lines_changed = 10 };
    edits = @(@{ symbol = "compute_v2"; body = "step = x + bonus`nreturn step" })
}
Check "scope contract accepts in-scope body edit with preserved signature" ($rContractOk.ok -and $rContractOk.result.replaced -eq 1) $rContractOk

# 3. Semantic change previews
Check "receipt carries semantic change preview with modified symbols and signature_changed" ($rContractOk.result.files[0].semantic.modified.Count -eq 1 -and $rContractOk.result.files[0].semantic.modified[0].name -eq "compute_v2" -and $rContractOk.result.files[0].semantic.modified[0].signature_changed -eq $false -and $rAstSig.result.files[0].semantic.modified[0].signature_changed -eq $true) @{ body = $rContractOk.result.files[0].semantic; sig = $rAstSig.result.files[0].semantic }

# 4. Project validation before commit
$valGate = "param([string]`$Root)`n`$p = Join-Path `$Root 'pkg\val_target.py'`nif ((Test-Path `$p) -and ((Get-Content -Raw `$p) -match 'FORBIDDEN')) { [Console]::Error.WriteLine('forbidden token'); exit 1 }`nexit 0`n"
[void](Q "apply" @{ path = "val_gate.ps1"; mode = "upsert"; text = $valGate })
$rValFail = Q "apply" @{
    path = "pkg/val_target.py"; mode = "upsert"; text = "x = 'FORBIDDEN'`n";
    validate = @("powershell", "-NoProfile", "-File", "val_gate.ps1", "{root}")
}
Check "project validation before commit refuses and rolls back staged files" ((-not $rValFail.ok) -and $rValFail.error.code -eq "check_failed" -and (-not (Test-Path (Join-Path $root "pkg\val_target.py")))) $rValFail
$rValPass = Q "apply" @{
    path = "pkg/val_target.py"; mode = "upsert"; text = "x = 'ALLOWED'`n";
    validate = @("powershell", "-NoProfile", "-File", "val_gate.ps1", "{root}")
}
Check "project validation before commit accepts valid staged changes" ($rValPass.ok -and $rValPass.result.validation -eq "ok") $rValPass

# 5. Streaming transaction events and journal events op
$rStream = Q "apply" @{ path = "pkg/streamed.py"; mode = "upsert"; text = "s = 1`n"; stream = $true }
Check "apply with stream:true emits per-phase events in receipt" ($rStream.ok -and $rStream.result.events.Count -ge 3 -and $rStream.result.events[0].phase -eq "compile") $rStream
$rEvents = Q "events" @{ since_offset = 0; limit = 10 }
Check "events op reads transaction journal with next_offset" ($rEvents.ok -and $rEvents.result.count -ge 1 -and $rEvents.result.next_offset -gt 0) $rEvents

# 6. Persistent multi-file undo & redo + multi-step undo
$rpr1 = Q "apply" @{ path = "pkg/redo_demo.py"; mode = "upsert"; text = "state = 10`n" }
$rpr2 = Q "apply" @{ path = "pkg/redo_demo.py"; edits = @(@{ find = "state = 10"; with = "state = 20" }) }
$rprUndo = Q "undo" @{}
$rprRedo = Q "redo" @{}
$redoText = [System.IO.File]::ReadAllText((Join-Path $root "pkg\redo_demo.py"))
Check "persistent undo followed by redo restores the transaction" ($rprUndo.ok -and $rprRedo.ok -and $rprRedo.result.redone_txn -eq $rpr2.result.txn -and $redoText -eq "state = 20`n") @{ undo = $rprUndo; redo = $rprRedo; text = $redoText }
$rpr3 = Q "apply" @{ path = "pkg/redo_demo.py"; edits = @(@{ find = "state = 20"; with = "state = 30" }) }
$rprSteps = Q "undo" @{ steps = 2 }
$stepsText = [System.IO.File]::ReadAllText((Join-Path $root "pkg\redo_demo.py"))
Check "undo with steps:2 reverts two transactions in one call" ($rprSteps.ok -and $rprSteps.result.steps_reverted -eq 2 -and $stepsText -eq "state = 10`n") @{ res = $rprSteps; text = $stepsText }

# 7. Three-way proposal rebasing
$rebInit = Q "apply" @{ path = "pkg/rebase_demo.py"; mode = "upsert"; text = "a = 1`nb = 2`nc = 3`nd = 4`ne = 5`n" }
$baseSha = $rebInit.result.files[0].sha256
$rebConcurrent = Q "apply" @{ path = "pkg/rebase_demo.py"; edits = @(@{ find = "a = 1"; with = "a = 100" }) }
$rebMerged = Q "apply" @{
    path = "pkg/rebase_demo.py"; expect = $baseSha; rebase = $true;
    edits = @(@{ find = "e = 5"; with = "e = 500" })
}
$rebText = [System.IO.File]::ReadAllText((Join-Path $root "pkg\rebase_demo.py"))
Check "3-way proposal rebasing merges non-overlapping edits against stale expect sha256" ($rebMerged.ok -and $rebMerged.result.files[0].rebased -eq $true -and $rebMerged.result.files[0].base_sha256 -eq $baseSha -and $rebText -eq "a = 100`nb = 2`nc = 3`nd = 4`ne = 500`n") @{ merged = $rebMerged; text = $rebText }
$rebConflict = Q "apply" @{
    path = "pkg/rebase_demo.py"; expect = $baseSha; rebase = $true;
    edits = @(@{ find = "a = 1"; with = "a = 999" })
}
Check "3-way proposal rebasing refuses overlapping concurrent edits with rebase_conflict" ((-not $rebConflict.ok) -and $rebConflict.error.code -eq "rebase_conflict") $rebConflict

# 8. Resolved reference and impact graphs
[void](Q "apply" @{ files = @(
    @{ path = "pkg/ig_def.py"; mode = "upsert"; text = "def calc_metric(v):`n    return v * 10`n" },
    @{ path = "pkg/ig_use.py"; mode = "upsert"; text = "from pkg.ig_def import calc_metric`n`ndef run_report():`n    return calc_metric(7)`n" }
)})
$rImpact = Q "impact" @{ symbol = "calc_metric"; path = "pkg/ig_def.py" }
Check "impact op returns resolved definitions, references with enclosing symbol, dependents, and affected_symbols" ($rImpact.ok -and $rImpact.result.definitions.Count -ge 1 -and $rImpact.result.references.Count -ge 1 -and ($rImpact.result.affected_symbols -contains "pkg/ig_use.py:run_report") -and ($rImpact.result.dependents -contains "pkg/ig_use.py")) $rImpact

# 9. Discoverable capabilities and schemas
$rCaps = Q "capabilities" @{}
$rSchema = Q "schema" @{ op = "apply" }
Check "capabilities and schema ops return machine-readable metadata" ($rCaps.ok -and ($rCaps.result.symbol_edit_modes -contains "body") -and ($rCaps.result.contract_fields -contains "preserve_signatures") -and $rSchema.ok -and ($rSchema.result.schemas.apply.fields -contains "rebase")) @{ caps = $rCaps; schema = $rSchema }

# 10. Signed releases and update verification
New-Item -ItemType Directory -Force -Path (Join-Path $root "rel_test") | Out-Null
[System.IO.File]::WriteAllText((Join-Path $root "rel_test\artifact.txt"), "qark 0.3.0 binary payload`n")
$rSignNoKey = Q "release.sign" @{ dir = "rel_test"; version = "0.3.0" }
Check "release.sign refuses missing key without QARK_RELEASE_KEY" ((-not $rSignNoKey.ok) -and $rSignNoKey.error.code -eq "release_key_required") $rSignNoKey
$rSign = Q "release.sign" @{ dir = "rel_test"; version = "0.3.0"; key = "test-release-secret-key" }
$rVerifyOk = Q "release.verify" @{ dir = "rel_test"; key = "test-release-secret-key" }
Check "release.sign and release.verify sign and validate release artifacts with RFC 2104 HMAC-SHA256" ($rSign.ok -and $rSign.result.files -eq 1 -and $rVerifyOk.ok -and $rVerifyOk.result.verified -eq $true) @{ sign = $rSign; verify = $rVerifyOk }
[System.IO.File]::WriteAllText((Join-Path $root "rel_test\artifact.txt"), "tampered payload`n")
$rVerifyBad = Q "release.verify" @{ dir = "rel_test"; key = "test-release-secret-key" }
Check "release.verify detects tampered release artifact" ((-not $rVerifyBad.ok) -and $rVerifyBad.error.code -eq "release_tampered") $rVerifyBad

$w.StandardInput.Close()
[void]$w.WaitForExit(5000)

# two processes race to create one file with different content: exactly one wins
$race = Join-Path $root "race"
New-Item -ItemType Directory $race | Out-Null
$specs = @(1, 2) | ForEach-Object {
    $f = Join-Path $race "spec$_.json"
    (@{ path = "won.txt"; text = "writer $_`n"; check = $false } | ConvertTo-Json -Compress) | Set-Content -NoNewline -Path $f
    $f
}
$procs = $specs | ForEach-Object { Start-Process -FilePath $Qark -ArgumentList @("apply", "`"$_`"", "--root", "`"$race`"") -NoNewWindow -PassThru -RedirectStandardOutput ($_ + ".out") }
$procs | ForEach-Object { $_.WaitForExit() }
$outs = $specs | ForEach-Object { Get-Content -Raw ($_ + ".out") | ConvertFrom-Json }
$wins = @($outs | Where-Object { $_.ok }).Count
$conf = @($outs | Where-Object { -not $_.ok -and $_.error.code -eq "conflict" }).Count
Check "racing creators: one wins, one conflicts" ($wins -eq 1 -and $conf -eq 1) $outs

# qark apply - reads the spec from stdin
$stdinDir = Join-Path $root "stdin"
New-Item -ItemType Directory $stdinDir | Out-Null
$spec = @{ path = "pipe.txt"; mode = "upsert"; text = "p`n" } | ConvertTo-Json -Compress
$pipeOut = $spec | & $Qark apply "-" --root $stdinDir
$pipe = $pipeOut | ConvertFrom-Json
Check "apply - reads the spec from stdin" ($pipe.ok -and $pipe.result.files[0].status -eq "created") $pipe

# mcp
$m = Start-Worker @("mcp", "--root", "`"$root`"")
function M([string]$method, $params, $mid) {
    $msg = @{ jsonrpc = "2.0"; id = $mid; method = $method; params = $params } | ConvertTo-Json -Compress -Depth 20
    $m.StandardInput.WriteLine($msg)
    return ((Read-Reply $m $msg) | ConvertFrom-Json)
}
$init = M "initialize" @{ protocolVersion = "2025-06-18"; capabilities = @{}; clientInfo = @{ name = "suite"; version = "1" } } 1
Check "mcp initialize advertises tools, resources, and prompts" ($init.result.protocolVersion -eq "2025-06-18" -and $init.result.serverInfo.name -eq "qark" -and $init.result.capabilities.tools -and $init.result.capabilities.resources -and $init.result.capabilities.prompts) $init
$m.StandardInput.WriteLine('{"jsonrpc":"2.0","method":"notifications/initialized"}')
$tl = M "tools/list" @{} 2
Check "mcp tools/list has nine ergonomic tools with schemas" ($tl.result.tools.Count -eq 9 -and $tl.result.tools[0].inputSchema.type -eq "object" -and ($tl.result.tools | Where-Object { $_.name -eq "qark_edit" }) -and ($tl.result.tools | Where-Object { $_.name -eq "qark_impact" }) -and ($tl.result.tools | Where-Object { $_.name -eq "qark_undo" }) -and ($tl.result.tools | Where-Object { $_.name -eq "qark_check" })) $tl
$call = M "tools/call" @{ name = "qark_apply"; arguments = @{ path = "mcp/hello.py"; text = "def greet(who):`n    return 'hi ' + who`n"; check = $false } } 3
Check "mcp qark_apply" ((-not $call.result.isError) -and $call.result.structuredContent.created -eq 1 -and $call.result.content[0].type -eq "text") $call
$call = M "tools/call" @{ name = "qark_apply"; arguments = @{ path = "../x"; text = "x" } } 4
Check "mcp refusal sets isError" ($call.result.isError -and $call.result.structuredContent.code -eq "path_dots") $call
$fullHello = (Join-Path $root "mcp\hello.py")
$callEdit = M "tools/call" @{ name = "qark_edit"; arguments = @{ path = $fullHello; symbol = "greet"; body = "return 'hello ' + who"; check = $false } } 5
Check "mcp qark_edit supports flat AST symbol edit and strips workspace root from full paths" ((-not $callEdit.result.isError) -and $callEdit.result.structuredContent.replaced -eq 1 -and $callEdit.result.structuredContent.files[0].semantic.modified[0].name -eq "greet") $callEdit
$call = M "tools/call" @{ name = "qark_read"; arguments = @{ path = $fullHello } } "five"
Check "mcp string ids echo and read strips workspace root prefix" ($call.id -eq "five" -and $call.result.structuredContent.files[0].text -eq "def greet(who):`n    return 'hello ' + who`n") $call
$callImp = M "tools/call" @{ name = "qark_impact"; arguments = @{ symbol = "greet"; glob = "mcp/*.py" } } 8
Check "mcp qark_impact traces symbol definitions" ((-not $callImp.result.isError) -and $callImp.result.structuredContent.definitions.Count -eq 1 -and $callImp.result.structuredContent.definitions[0].path -eq "mcp/hello.py") $callImp
$callUndo = M "tools/call" @{ name = "qark_undo"; arguments = @{} } 9
$callRedo = M "tools/call" @{ name = "qark_undo"; arguments = @{ redo = $true } } 10
Check "mcp qark_undo reverts and redoes transactions" ((-not $callUndo.result.isError) -and (-not $callRedo.result.isError) -and $callRedo.result.structuredContent.redone_txn -eq $callEdit.result.structuredContent.txn) @{ undo = $callUndo; redo = $callRedo }
$callCheck = M "tools/call" @{ name = "qark_check"; arguments = @{ capabilities = $true } } 11
Check "mcp qark_check inspects capabilities" ((-not $callCheck.result.isError) -and ($callCheck.result.structuredContent.features -contains "ast_symbol_edits")) $callCheck
$resList = M "resources/list" @{} 12
$resRead = M "resources/read" @{ uri = "qark://capabilities" } 13
Check "mcp resources/list and resources/read expose live workspace resources" ($resList.result.resources.Count -eq 4 -and $resRead.result.contents[0].uri -eq "qark://capabilities") @{ list = $resList; read = $resRead }
$prList = M "prompts/list" @{} 14
$prGet = M "prompts/get" @{ name = "qark-edit-symbol"; arguments = @{ path = "mcp/hello.py"; symbol = "greet" } } 15
Check "mcp prompts/list and prompts/get return guided workflows" ($prList.result.prompts.Count -eq 2 -and $prGet.result.messages[0].content.text.Contains("qark_edit")) @{ list = $prList; get = $prGet }
$call = M "tools/call" @{ name = "qark_search"; arguments = @{ glob = "mcp/*.py" } } 7
Check "mcp qark_search lists matching paths" ((-not $call.result.isError) -and ($call.result.structuredContent.paths -contains "mcp/hello.py")) $call
$bad = M "nope/method" @{} 6
Check "mcp unknown method is -32601" ($bad.error.code -eq -32601) $bad
$m.StandardInput.Close()
[void]$m.WaitForExit(5000)

# ==============================================================================
# AutoCode Regression Matrix (9 cases)
# ==============================================================================

# Case 1: Valid and invalid JS under a default/CommonJS workspace
$cjsRoot = Join-Path $root "autocode-cjs"
New-Item -ItemType Directory -Force -Path $cjsRoot | Out-Null
$wcjs = Start-Worker @("--headless", "--stdio", "--root", "`"$cjsRoot`"")
function QCjs([string]$op, $argsObj) {
    $script:id++
    $req = @{ id = $script:id; op = $op; args = $argsObj } | ConvertTo-Json -Compress -Depth 20
    $wcjs.StandardInput.WriteLine($req)
    return ((Read-Reply $wcjs $req) | ConvertFrom-Json)
}
$rCjsOk = QCjs "apply" @{ path = "src/good.js"; text = "const x = 1;`nmodule.exports = { x };`n" }
Check "AutoCode #1a: valid JS in CommonJS workspace passes with validation_complete:true" ($rCjsOk.ok -and $rCjsOk.result.validation_complete -eq $true -and $rCjsOk.result.check_policy -eq "strict" -and $rCjsOk.result.checks.ok -eq 1 -and $rCjsOk.result.files[0].check -eq "ok") $rCjsOk
$rCjsBad = QCjs "apply" @{ path = "src/bad.js"; text = "const x = ;`n" }
Check "AutoCode #1b: invalid JS in CommonJS workspace is refused with check_failed" ((-not $rCjsBad.ok) -and $rCjsBad.error.code -eq "check_failed" -and $rCjsBad.error.validation_complete -eq $false -and $rCjsBad.error.files[0].check -eq "failed" -and (-not (Test-Path (Join-Path $cjsRoot "src\bad.js")))) $rCjsBad
$wcjs.StandardInput.Close()
[void]$wcjs.WaitForExit(5000)

# Case 2: Valid and invalid JS under an ESM workspace (package.json with "type":"module") via NDJSON and MCP
$esmRoot = Join-Path $root "autocode-esm"
New-Item -ItemType Directory -Force -Path $esmRoot | Out-Null
[System.IO.File]::WriteAllText((Join-Path $esmRoot "package.json"), '{"type":"module"}', $utf8)
$wesm = Start-Worker @("--headless", "--stdio", "--root", "`"$esmRoot`"")
function QEsm([string]$op, $argsObj) {
    $script:id++
    $req = @{ id = $script:id; op = $op; args = $argsObj } | ConvertTo-Json -Compress -Depth 20
    $wesm.StandardInput.WriteLine($req)
    return ((Read-Reply $wesm $req) | ConvertFrom-Json)
}
$rEsmReproDry = QEsm "apply" @{
    dry_run = $true
    files = @(
        @{ path = "repro/invalid.mjs"; text = "export const broken = ;`n" },
        @{ path = "repro/duplicate.js"; text = "const maze = 1;`nconst maze = 2;`n" }
    )
}
Check "AutoCode #2a: ESM workspace dry_run refuses invalid.mjs and duplicate.js (ready:false, check:failed)" ($rEsmReproDry.ok -and $rEsmReproDry.result.ready -eq $false -and $rEsmReproDry.result.validation_complete -eq $false -and $rEsmReproDry.result.files[0].check -eq "failed" -and $rEsmReproDry.result.files[1].check -eq "failed" -and (Test-Path (Join-Path $esmRoot ".qark\checkers\check.cjs"))) $rEsmReproDry
$rEsmReproApply = QEsm "apply" @{
    files = @(
        @{ path = "repro/invalid.mjs"; text = "export const broken = ;`n" },
        @{ path = "repro/duplicate.js"; text = "const maze = 1;`nconst maze = 2;`n" }
    )
}
Check "AutoCode #2b: ESM workspace real apply refuses invalid JS and writes nothing" ((-not $rEsmReproApply.ok) -and $rEsmReproApply.error.code -eq "check_failed" -and (-not (Test-Path (Join-Path $esmRoot "repro\invalid.mjs"))) -and (-not (Test-Path (Join-Path $esmRoot "repro\duplicate.js")))) $rEsmReproApply
$rEsmValid = QEsm "apply" @{ path = "src/mod.js"; text = "export const answer = 42;`n" }
Check "AutoCode #2c: ESM workspace accepts valid ES module syntax in .js with validation_complete:true" ($rEsmValid.ok -and $rEsmValid.result.validation_complete -eq $true -and $rEsmValid.result.files[0].check -eq "ok") $rEsmValid
$wesm.StandardInput.Close()
[void]$wesm.WaitForExit(5000)

$mesm = Start-Worker @("mcp", "--root", "`"$esmRoot`"")
function MEsm([string]$method, $params, $mid) {
    $msg = @{ jsonrpc = "2.0"; id = $mid; method = $method; params = $params } | ConvertTo-Json -Compress -Depth 20
    $mesm.StandardInput.WriteLine($msg)
    return ((Read-Reply $mesm $msg) | ConvertFrom-Json)
}
[void](MEsm "initialize" @{ protocolVersion = "2025-06-18"; capabilities = @{}; clientInfo = @{ name = "esm"; version = "1" } } 1)
$mesm.StandardInput.WriteLine('{"jsonrpc":"2.0","method":"notifications/initialized"}')
$mcpEsmDry = MEsm "tools/call" @{
    name = "qark_apply"
    arguments = @{
        dry_run = $true
        files = @(
            @{ path = "repro/invalid.mjs"; text = "export const broken = ;`n" },
            @{ path = "repro/duplicate.js"; text = "const maze = 1;`nconst maze = 2;`n" }
        )
    }
} 2
Check "AutoCode #2d: MCP qark_apply in ESM workspace sets ready:false on invalid JS dry_run" ((-not $mcpEsmDry.result.isError) -and $mcpEsmDry.result.structuredContent.ready -eq $false -and $mcpEsmDry.result.structuredContent.validation_complete -eq $false -and $mcpEsmDry.result.structuredContent.files[0].check -eq "failed") $mcpEsmDry
$mcpEsmApply = MEsm "tools/call" @{
    name = "qark_apply"
    arguments = @{
        path = "tests/game-smoke.test.mjs"
        text = "export function bad() { return ); }`n"
    }
} 3
Check "AutoCode #2e: MCP qark_apply in ESM workspace refuses invalid .mjs write with isError:true" ($mcpEsmApply.result.isError -eq $true -and $mcpEsmApply.result.structuredContent.code -eq "check_failed" -and (-not (Test-Path (Join-Path $esmRoot "tests\game-smoke.test.mjs")))) $mcpEsmApply
$mesm.StandardInput.Close()
[void]$mesm.WaitForExit(5000)

# Case 3: Nested repository inheriting "type":"module" from an ancestor directory
$nestedRoot = Join-Path $esmRoot "packages\nested-repo"
New-Item -ItemType Directory -Force -Path $nestedRoot | Out-Null
$wnest = Start-Worker @("--headless", "--stdio", "--root", "`"$nestedRoot`"")
function QNest([string]$op, $argsObj) {
    $script:id++
    $req = @{ id = $script:id; op = $op; args = $argsObj } | ConvertTo-Json -Compress -Depth 20
    $wnest.StandardInput.WriteLine($req)
    return ((Read-Reply $wnest $req) | ConvertFrom-Json)
}
$rNestValid = QNest "apply" @{ path = "index.js"; text = "export const nested = true;`n" }
$rNestInvalid = QNest "apply" @{ path = "broken.js"; text = "export const broken = ;`n" }
Check "AutoCode #3: nested repo inheriting ancestor ESM package.json validates without loader failure and rejects broken JS" ($rNestValid.ok -and $rNestValid.result.validation_complete -eq $true -and (-not $rNestInvalid.ok) -and $rNestInvalid.error.code -eq "check_failed") @{ valid = $rNestValid; invalid = $rNestInvalid }
$wnest.StandardInput.Close()
[void]$wnest.WaitForExit(5000)

# Case 4: .js, .mjs, and .cjs input module semantics stay separate from helper format
$wesm2 = Start-Worker @("--headless", "--stdio", "--root", "`"$esmRoot`"")
function QEsm2([string]$op, $argsObj) {
    $script:id++
    $req = @{ id = $script:id; op = $op; args = $argsObj } | ConvertTo-Json -Compress -Depth 20
    $wesm2.StandardInput.WriteLine($req)
    return ((Read-Reply $wesm2 $req) | ConvertFrom-Json)
}
$rCjsInEsmBad = QEsm2 "apply" @{ path = "lib/legacy.cjs"; text = "export const nope = 1;`n" }
$rCjsInEsmGood = QEsm2 "apply" @{ path = "lib/legacy.cjs"; text = "const fs = require('fs');`nmodule.exports = { fs };`n" }
$rMjsInEsmGood = QEsm2 "apply" @{ path = "lib/modern.mjs"; text = "export const ok = 123;`n" }
Check "AutoCode #4: .cjs rejects export syntax in ESM workspace while .cjs require and .mjs export succeed" ((-not $rCjsInEsmBad.ok) -and $rCjsInEsmBad.error.code -eq "check_failed" -and $rCjsInEsmGood.ok -and $rMjsInEsmGood.ok) @{ cjsBad = $rCjsInEsmBad; cjsGood = $rCjsInEsmGood; mjsGood = $rMjsInEsmGood }

# Case 5: Duplicate let/const declarations report line and column
$rDupConst = QEsm2 "apply" @{ path = "lib/dup.js"; text = "const maze = 1;`nconst maze = 2;`n" }
$rDupLet = QEsm2 "apply" @{ path = "lib/dup_let.mjs"; text = "let score = 0;`nlet score = 1;`n" }
Check "AutoCode #5: duplicate const/let declarations are rejected with line 2 and column > 0" ((-not $rDupConst.ok) -and $rDupConst.error.code -eq "check_failed" -and $rDupConst.error.files[0].line -eq 2 -and $rDupConst.error.files[0].col -gt 0 -and $rDupConst.error.files[0].check_message -match "maze" -and (-not $rDupLet.ok) -and $rDupLet.error.files[0].line -eq 2 -and $rDupLet.error.files[0].check_message -match "score") @{ dupConst = $rDupConst; dupLet = $rDupLet }
$wesm2.StandardInput.Close()
[void]$wesm2.WaitForExit(5000)

# Case 6: Checker infrastructure failures (crash, empty stdout, malformed JSON, count mismatch) fail closed with checker_error
$failRoot = Join-Path $root "autocode-checker-fail"
New-Item -ItemType Directory -Force -Path $failRoot | Out-Null
$crashScript = Join-Path $failRoot "fake-crash.cjs"
$emptyScript = Join-Path $failRoot "fake-empty.cjs"
$malformedScript = Join-Path $failRoot "fake-malformed.cjs"
$mismatchScript = Join-Path $failRoot "fake-mismatch.cjs"
[System.IO.File]::WriteAllText($crashScript, "process.stderr.write('Simulated checker crash\n'); process.exit(1);`n", $utf8)
[System.IO.File]::WriteAllText($emptyScript, "process.exit(0);`n", $utf8)
[System.IO.File]::WriteAllText($malformedScript, "process.stdout.write('NOT_JSON\n'); process.exit(0);`n", $utf8)
[System.IO.File]::WriteAllText($mismatchScript, "process.stdout.write('[]\n'); process.exit(0);`n", $utf8)

function Run-OneShotWithEnv([string]$envScript, [hashtable]$specTable) {
    $specPath = Join-Path $failRoot "oneshot-spec.json"
    ($specTable | ConvertTo-Json -Compress -Depth 20) | Set-Content -NoNewline -Encoding utf8 -Path $specPath
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Qark
    $psi.Arguments = "apply `"$specPath`" --root `"$failRoot`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables["QARK_CHECKER_SCRIPT"] = $envScript
    $p = [System.Diagnostics.Process]::Start($psi)
    $outText = $p.StandardOutput.ReadToEnd()
    [void]$p.WaitForExit(15000)
    return ($outText | ConvertFrom-Json)
}

$rCrash = Run-OneShotWithEnv $crashScript @{ path = "app.js"; text = "const ok = 1;`n" }
Check "AutoCode #6a: crashing checker fails closed with code:checker_error and sanitized diagnostics" ((-not $rCrash.ok) -and $rCrash.error.code -eq "checker_error" -and $rCrash.error.validation_complete -eq $false -and $rCrash.error.checker_diagnostics[0].category -eq "crash" -and $rCrash.error.checker_diagnostics[0].exit_code -eq 1 -and $rCrash.error.checker_diagnostics[0].stderr -match "Simulated checker crash" -and (-not (Test-Path (Join-Path $failRoot "app.js")))) $rCrash

$rCrashDry = Run-OneShotWithEnv $crashScript @{ dry_run = $true; path = "app.js"; text = "const ok = 1;`n" }
Check "AutoCode #6b: crashing checker on dry_run reports ready:false and check:error" ($rCrashDry.ok -and $rCrashDry.result.ready -eq $false -and $rCrashDry.result.validation_complete -eq $false -and $rCrashDry.result.files[0].check -eq "error" -and $rCrashDry.result.checker_diagnostics[0].category -eq "crash") $rCrashDry

$rEmpty = Run-OneShotWithEnv $emptyScript @{ path = "app.js"; text = "const ok = 1;`n" }
Check "AutoCode #6c: empty checker stdout fails closed with category:empty_output" ((-not $rEmpty.ok) -and $rEmpty.error.code -eq "checker_error" -and $rEmpty.error.checker_diagnostics[0].category -eq "empty_output") $rEmpty

$rMalformed = Run-OneShotWithEnv $malformedScript @{ path = "app.js"; text = "const ok = 1;`n" }
Check "AutoCode #6d: malformed non-JSON checker output fails closed with category:malformed_output" ((-not $rMalformed.ok) -and $rMalformed.error.code -eq "checker_error" -and $rMalformed.error.checker_diagnostics[0].category -eq "malformed_output") $rMalformed

$rMismatch = Run-OneShotWithEnv $mismatchScript @{ path = "app.js"; text = "const ok = 1;`n" }
Check "AutoCode #6e: wrong response array length fails closed with category:count_mismatch" ((-not $rMismatch.ok) -and $rMismatch.error.code -eq "checker_error" -and $rMismatch.error.checker_diagnostics[0].category -eq "count_mismatch") $rMismatch

$rPermissive = Run-OneShotWithEnv $crashScript @{ check = "permissive"; path = "perm.js"; text = "const ok = 1;`n" }
Check "AutoCode #6f: explicit check:permissive policy allows write on checker crash with validation_complete:false" ($rPermissive.ok -and $rPermissive.result.check_policy -eq "permissive" -and $rPermissive.result.validation_complete -eq $false -and $rPermissive.result.checks.error -eq 1 -and (Test-Path (Join-Path $failRoot "perm.js"))) $rPermissive

# Case 7: Mixed batch atomicity (valid JSON + invalid or uncheckable JS publishes neither)
$rMixedSyntax = Run-OneShotWithEnv "" @{
    files = @(
        @{ path = "batch/valid.json"; text = "{`"ok`": true}`n" },
        @{ path = "batch/invalid.js"; text = "export const broken = ;`n" }
    )
}
$rMixedCrash = Run-OneShotWithEnv $crashScript @{
    files = @(
        @{ path = "batch/valid2.json"; text = "{`"ok`": true}`n" },
        @{ path = "batch/crash.js"; text = "const a = 1;`n" }
    )
}
Check "AutoCode #7: mixed batch with valid JSON and invalid/crashed JS publishes neither file" ((-not $rMixedSyntax.ok) -and (-not (Test-Path (Join-Path $failRoot "batch\valid.json"))) -and (-not $rMixedCrash.ok) -and (-not (Test-Path (Join-Path $failRoot "batch\valid2.json")))) @{ syntax = $rMixedSyntax; crash = $rMixedCrash }

# Case 8: Structured repair feedback (mismatch_category, col, target_lines, actual_line) and changed_lines in receipts & events
$repRoot = Join-Path $root "autocode-repair"
New-Item -ItemType Directory -Force -Path $repRoot | Out-Null
$wrep = Start-Worker @("--headless", "--stdio", "--root", "`"$repRoot`"")
function QRep([string]$op, $argsObj) {
    $script:id++
    $req = @{ id = $script:id; op = $op; args = $argsObj } | ConvertTo-Json -Compress -Depth 20
    $wrep.StandardInput.WriteLine($req)
    return ((Read-Reply $wrep $req) | ConvertFrom-Json)
}
$rSeed = QRep "apply" @{
    path = "src/game.js"
    text = "function init() {`n  return 0;`n}`n`nfunction stepPlayer(state) {`n  const speed = state.baseSpeed * 2;`n  return speed;`n}`n"
}
$rRepairNear = QRep "apply" @{
    path = "src/game.js"
    edits = @(
        @{ within = @{ symbol = "stepPlayer" }; find = "  const speed = state.baseSpeed * 999;"; replace = "  const speed = 1;" }
    )
}
Check "AutoCode #8a: edit failure includes mismatch_category, col, target_lines, and actual_line" ((-not $rRepairNear.ok) -and $rRepairNear.error.code -eq "edit_not_found" -and $rRepairNear.error.mismatch_category -eq "near_miss" -and $rRepairNear.error.line -eq 6 -and $rRepairNear.error.col -gt 1 -and $rRepairNear.error.target_lines[0] -eq 5 -and $rRepairNear.error.target_lines[1] -eq 8 -and $rRepairNear.error.actual_line -eq "  const speed = state.baseSpeed * 2;") $rRepairNear

$rCoordEdit = QRep "apply" @{
    path = "src/game.js"
    edits = @(
        @{ within = @{ symbol = "stepPlayer" }; find = "  const speed = state.baseSpeed * 2;"; replace = "  const speed = state.baseSpeed * 4;" }
    )
}
$rRepEvents = QRep "events" @{ since_offset = 0; limit = 10 }
Check "AutoCode #8b: receipt and committed journal events include changed_lines and validation_complete" ($rCoordEdit.ok -and $rCoordEdit.result.files[0].changed_lines[0] -eq 6 -and $rCoordEdit.result.files[0].changed_lines[1] -eq 6 -and $rRepEvents.ok -and $rRepEvents.result.events[-1].event -eq "transaction.committed" -and $rRepEvents.result.events[-1].validation_complete -eq $true -and $rRepEvents.result.events[-1].files[0].changed_lines[0] -eq 6) @{ receipt = $rCoordEdit; events = $rRepEvents }

# Case 9: One-shot vs warm-process checker parity
$warmInvalid = QRep "apply" @{ dry_run = $true; path = "src/parity.js"; text = "const a = 1;`nconst a = 2;`n" }
$oneShotInvalid = Run-OneShotWithEnv "" @{ dry_run = $true; path = "src/parity.js"; text = "const a = 1;`nconst a = 2;`n" }
Check "AutoCode #9: one-shot and warm-process checker runs produce identical validation outcomes" ($warmInvalid.result.ready -eq $oneShotInvalid.result.ready -and $warmInvalid.result.validation_complete -eq $oneShotInvalid.result.validation_complete -and $warmInvalid.result.files[0].check -eq $oneShotInvalid.result.files[0].check -and $warmInvalid.result.files[0].line -eq $oneShotInvalid.result.files[0].line) @{ warm = $warmInvalid; oneshot = $oneShotInvalid }
$wrep.StandardInput.Close()
[void]$wrep.WaitForExit(5000)

# ==============================================================================
# Adversarial Review Regression Suite (Q01 - Q40)
# ==============================================================================
$advRoot = Join-Path $root "adv-review"
New-Item -ItemType Directory -Force -Path $advRoot | Out-Null
$wadv = Start-Worker @("--headless", "--stdio", "--root", "`"$advRoot`"")
function QAdv([string]$op, $argsObj) {
    $script:id++
    $req = @{ id = $script:id; op = $op; args = $argsObj } | ConvertTo-Json -Compress -Depth 20
    $wadv.StandardInput.WriteLine($req)
    return ((Read-Reply $wadv $req) | ConvertFrom-Json)
}

# Q01: Write-ahead log (WAL) crash recovery restores interrupted multi-file transaction on next lock
[System.IO.File]::WriteAllText((Join-Path $advRoot "wal_existing.txt"), "partial-new`n", $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot "wal_created.txt"), "orphan-created`n", $utf8)
New-Item -ItemType Directory -Force -Path (Join-Path $advRoot ".qark\undo") | Out-Null
$walCreatedSha = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($utf8.GetBytes("orphan-created`n")))).Replace("-", "").ToLower()
$walExistingNewSha = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($utf8.GetBytes("partial-new`n")))).Replace("-", "").ToLower()
$walExistingOldSha = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($utf8.GetBytes("original-clean`n")))).Replace("-", "").ToLower()
$walSnap = @{
    txn = "deadbeef12345678"
    files = @(
        @{ path = "wal_existing.txt"; status = "replaced"; old_text = "original-clean`n"; prev_sha256 = $walExistingOldSha; sha256 = $walExistingNewSha; old_perm = 420 },
        @{ path = "wal_created.txt"; status = "created"; new_text = "orphan-created`n"; sha256 = $walCreatedSha }
    )
} | ConvertTo-Json -Compress -Depth 10
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\undo\deadbeef12345678.json"), $walSnap, $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), '{"txn":"deadbeef12345678","state":"publishing"}', $utf8)
$rAfterWal = QAdv "apply" @{ path = "wal_probe.txt"; text = "after-recovery`n"; check = $false }
$walRestoredText = [System.IO.File]::ReadAllText((Join-Path $advRoot "wal_existing.txt"))
$walCreatedGone = -not (Test-Path (Join-Path $advRoot "wal_created.txt"))
$walFileCleared = -not (Test-Path (Join-Path $advRoot ".qark\wal.json"))
Check "Q01: WAL crash recovery restores interrupted replaced file and removes interrupted created file on next transaction" ($rAfterWal.ok -and $walRestoredText -eq "original-clean`n" -and $walCreatedGone -and $walFileCleared) @{ res = $rAfterWal; restored = $walRestoredText; createdGone = $walCreatedGone }

# Q03: Staged validation runs in an isolated staging tree without mutating live workspace during dry_run or failed validation
[void](QAdv "apply" @{ path = "live_protected.py"; mode = "upsert"; text = "VALUE = 1`n" })
$rDryValFail = QAdv "apply" @{
    dry_run = $true
    path = "live_protected.py"
    mode = "upsert"
    text = "VALUE = 999`n"
    validate = @("python", "-c", "import live_protected, sys; sys.exit(0 if live_protected.VALUE == 999 else 1)")
}
$liveDuringDry = [System.IO.File]::ReadAllText((Join-Path $advRoot "live_protected.py"))
Check "Q03: project validation evaluates staged candidate in isolated tree without mutating live workspace" ($rDryValFail.ok -and $rDryValFail.result.ready -eq $true -and $rDryValFail.result.validation -eq "ok" -and $liveDuringDry -eq "VALUE = 1`n") @{ dry = $rDryValFail; live = $liveDuringDry }

# Q06 & Q07: require_expect and idempotency_key
$rNoExp = QAdv "apply" @{ require_expect = $true; path = "live_protected.py"; mode = "upsert"; text = "VALUE = 2`n" }
Check "Q06: require_expect refuses modifying existing file without expect" ((-not $rNoExp.ok) -and $rNoExp.error.code -eq "expect_required" -and $rNoExp.error.current_sha256.Length -eq 64) $rNoExp
$rIdem1 = QAdv "apply" @{ idempotency_key = "idem-test-01"; path = "idem.py"; text = "x = 10`n" }
$rIdem2 = QAdv "apply" @{ idempotency_key = "idem-test-01"; path = "idem.py"; text = "x = 10`n" }
$rIdemMismatch = QAdv "apply" @{ idempotency_key = "idem-test-01"; path = "idem.py"; text = "x = 99`n" }
Check "Q07: idempotency_key replays stored receipt with replayed:true and rejects mismatched spec with idempotency_mismatch" ($rIdem1.ok -and $rIdem2.ok -and $rIdem2.result.replayed -eq $true -and $rIdem2.result.txn -eq $rIdem1.result.txn -and (-not $rIdemMismatch.ok) -and $rIdemMismatch.error.code -eq "idempotency_mismatch") @{ i1 = $rIdem1; i2 = $rIdem2; bad = $rIdemMismatch }

# Q09 & Q10: Glob contract enforcement & spec_glob_unsupported
$rGlobUnsup = QAdv "apply" @{ glob = "*.py"; expect = "00"; edits = @(@{ find = "VALUE"; replace = "V" }) }
$rGlobContract = QAdv "apply" @{
    glob = "live_*.py"
    contract = @{ max_lines_changed = 0 }
    edits = @(@{ find = "VALUE = 1"; replace = "VALUE = 2" })
}
Check "Q09/Q10: glob edits reject unsupported keys with spec_glob_unsupported and enforce contract" ((-not $rGlobUnsup.ok) -and $rGlobUnsup.error.code -eq "spec_glob_unsupported" -and (-not $rGlobContract.ok) -and $rGlobContract.error.code -eq "contract_violation") @{ unsup = $rGlobUnsup; contract = $rGlobContract }

# Q11, Q12, Q13: validation_complete false when ok==0, validate with check:false, per-file check:"required"
$rTxtOnly = QAdv "apply" @{ path = "notes.txt"; text = "plain text`n" }
$rValNoCfg = QAdv "apply" @{ path = "notes2.txt"; text = "plain`n"; check = $false; validate = $true }
$rFileReq = QAdv "apply" @{ files = @(@{ path = "notes3.txt"; text = "plain`n"; check = "required" }) }
Check "Q11/Q12/Q13: validation_complete is false when checks.ok==0, validate:true without config fails closed, and per-file check:required refuses unchecked filetype" ($rTxtOnly.ok -and $rTxtOnly.result.validation_complete -eq $false -and (-not $rValNoCfg.ok) -and (-not $rFileReq.ok) -and $rFileReq.error.code -eq "check_unavailable") @{ txt = $rTxtOnly; valNoCfg = $rValNoCfg; fileReq = $rFileReq }

# Q14 & Q15: Node CJS top-level return / require.main and candidate package.json in same batch
$rCjsTopReturn = QAdv "apply" @{
    files = @(
        @{ path = "cjs_pkg/package.json"; text = '{"type":"commonjs"}' + "`n" },
        @{ path = "cjs_pkg/cli.js"; text = "if (require.main === module) { return; }`nconst v = __dirname;`n" }
    )
}
$rEsmBatchInvalid = QAdv "apply" @{
    files = @(
        @{ path = "esm_pkg/package.json"; text = '{"type":"module"}' + "`n" },
        @{ path = "esm_pkg/app.js"; text = "if (require.main === module) { return; }`n" }
    )
}
Check "Q14/Q15: CJS wrapper accepts top-level return/require.main while candidate ESM package.json in same batch enforces ESM rules" ($rCjsTopReturn.ok -and $rCjsTopReturn.result.validation_complete -eq $true -and (-not $rEsmBatchInvalid.ok) -and $rEsmBatchInvalid.error.code -eq "check_failed") @{ cjs = $rCjsTopReturn; esm = $rEsmBatchInvalid }

# Q17, Q18, Q19, Q20: JS class methods, regex/template braces, token-aware rename, single-line body/signature, expect_signature
[void](QAdv "apply" @{
    path = "js/widget.js"
    text = "class Widget {`n  render() {`n    const rx = /}/g;`n    const tpl = ``hello `${name} }``;`n    const render = 'render should not rename in string';`n    return this.render();`n  }`n}`nfunction oneLiner(a) { return a + 1; }`n"
})
$rSymRead = QAdv "read" @{ path = "js/widget.js"; symbols = $true; content = $false }
$hasRenderMethod = @($rSymRead.result.files[0].symbols | Where-Object { $_.name -eq "render" -and $_.kind -eq "method" -and $_.parent -eq "Widget" }).Count -eq 1
$rOneLineEdit = QAdv "apply" @{
    path = "js/widget.js"
    edits = @(
        @{ symbol = "oneLiner"; expect_signature = "function oneLiner(a)"; body = "return a + 100;" },
        @{ symbol = "Widget.render"; rename = "paint" }
    )
}
$widgetText = [System.IO.File]::ReadAllText((Join-Path $advRoot "js\widget.js"))
Check "Q17/Q18/Q19/Q20: JS class methods with regex/template braces, qualified symbol rename skipping strings, expect_signature, and single-line body edit" ($hasRenderMethod -and ($null -eq $rSymRead.result.files[0].text) -and $rOneLineEdit.ok -and $widgetText.Contains("'render should not rename in string'") -and $widgetText.Contains("paint()") -and $widgetText.Contains("return a + 100;")) @{ sym = $rSymRead; edit = $rOneLineEdit; text = $widgetText }

# Q21: **/ zero-directory glob matching
$rGlobZero = QAdv "search" @{ glob = "js/**/*.js" }
Check "Q21: **/ matches zero intermediate directories (js/**/*.js matches js/widget.js)" ($rGlobZero.ok -and ($rGlobZero.result.paths -contains "js/widget.js")) $rGlobZero

# Q23: rebase_base_mismatch and base_unavailable
$rRebSeed = QAdv "apply" @{ path = "reb_check.py"; text = "a = 1`nb = 2`n" }
$rebCurSha = $rRebSeed.result.files[0].sha256
[void](QAdv "apply" @{ path = "reb_check.py"; mode = "upsert"; text = "a = 10`nb = 2`n" })
$rRebBadBase = QAdv "apply" @{
    path = "reb_check.py"
    expect = $rebCurSha
    rebase = $true
    base_text = "wrong base text`n"
    edits = @(@{ find = "b = 2"; replace = "b = 20" })
}
$rRebUnavail = QAdv "apply" @{
    path = "reb_check.py"
    expect = "1111111111111111111111111111111111111111111111111111111111111111"
    rebase = $true
    edits = @(@{ find = "b = 2"; replace = "b = 20" })
}
Check "Q23: rebase rejects mismatched base_text with rebase_base_mismatch and unknown expect hash with base_unavailable" ((-not $rRebBadBase.ok) -and $rRebBadBase.error.code -eq "rebase_base_mismatch" -and (-not $rRebUnavail.ok) -and $rRebUnavail.error.code -eq "base_unavailable") @{ badBase = $rRebBadBase; unavail = $rRebUnavail }

# Q34 & Q35: strict contract validation (contract_bad) and hunk-based max_lines_changed
$rBadContract = QAdv "apply" @{ path = "reb_check.py"; contract = @{ unknown_rule = 123 }; edits = @(@{ find = "b = 2"; replace = "b = 3" }) }
Check "Q34: unknown contract key is rejected with contract_bad" ((-not $rBadContract.ok) -and $rBadContract.error.code -eq "contract_bad") $rBadContract

# R2-01/R2-02: WAL committed roll-forward, dry_run non-mutation with pending WAL, and corrupt WAL refusal
$walTestFile = Join-Path $advRoot "wal_committed.txt"
[System.IO.File]::WriteAllText($walTestFile, "committed-v2`n", $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\undo\deadbeefcafebabe.json"), "{`"txn`":`"deadbeefcafebabe`",`"prev_txn`":`"`",`"files`":[{`"path`":`"wal_committed.txt`",`"status`":`"created`",`"new_sha256`":`"0000`"}]}", $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), "{`"txn`":`"deadbeefcafebabe`",`"state`":`"committed`"}", $utf8)
$rWalDry = QAdv "apply" @{ dry_run = $true; path = "wal_dry_probe.txt"; text = "probe`n" }
$walStillAfterDry = Test-Path (Join-Path $advRoot ".qark\wal.json")
$rWalRollForward = QAdv "apply" @{ path = "wal_next.txt"; text = "next`n" }
$walCommittedKept = ([System.IO.File]::ReadAllText($walTestFile) -eq "committed-v2`n")
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), "{corrupt_wal", $utf8)
$rWalCorrupt = QAdv "apply" @{ path = "wal_blocked.txt"; text = "blocked`n" }
$corruptWalPreserved = Test-Path (Join-Path $advRoot ".qark\wal.json")
Remove-Item -Force (Join-Path $advRoot ".qark\wal.json")
Check "R2-01/R2-02: dry_run leaves pending WAL untouched, committed WAL rolls forward, and corrupt WAL fails closed with recovery_required" ((-not $rWalDry.ok) -and $rWalDry.error.code -eq "recovery_required" -and $walStillAfterDry -and $rWalRollForward.ok -and $walCommittedKept -and (-not $rWalCorrupt.ok) -and $rWalCorrupt.error.code -eq "recovery_required" -and $corruptWalPreserved) @{ dry = $rWalDry; roll = $rWalRollForward; corrupt = $rWalCorrupt }

# R2-03: idempotency_key replays relative edit before spec.compile
[void](QAdv "apply" @{ path = "idem_edit.py"; mode = "upsert"; text = "val = 1`n" })
$idemEditSpec = @{ idempotency_key = "r2-idem-edit-1"; path = "idem_edit.py"; edits = @(@{ find = "val = 1"; replace = "val = 2" }) }
$rIdemE1 = QAdv "apply" $idemEditSpec
$rIdemE2 = QAdv "apply" $idemEditSpec
Check "R2-03: idempotency_key replays relative edit receipt with replayed:true and idempotent_replay:true" ($rIdemE1.ok -and $rIdemE2.ok -and $rIdemE2.result.replayed -eq $true -and $rIdemE2.result.idempotent_replay -eq $true) @{ e1 = $rIdemE1; e2 = $rIdemE2 }

# R2-10: multi-step undo across create -> delete leaves file absent, and redo restores sequence
$rStepCreate = QAdv "apply" @{ path = "ephemeral.txt"; text = "temp`n" }
$rStepDelete = QAdv "apply" @{ path = "ephemeral.txt"; delete = $true }
$rStepUndo2 = QAdv "undo" @{ steps = 2 }
$ephemeralAbsentAfterUndo2 = -not (Test-Path (Join-Path $advRoot "ephemeral.txt"))
Check "R2-10: undo steps:2 across create->delete leaves file absent" ($rStepCreate.ok -and $rStepDelete.ok -and $rStepUndo2.ok -and $ephemeralAbsentAfterUndo2) @{ u2 = $rStepUndo2; exists = (-not $ephemeralAbsentAfterUndo2) }

# R2-11: JS rename skips regex literal & shadowed parameter, rejects invalid identifier, and mixed-line body edit preserves signature
[void](QAdv "apply" @{
    path = "js/r2_ast.js"
    mode = "upsert"
    text = "function target(x) {`n  const re = /target/g;`n  const inner = (target) => target + 1;`n  return target(x - 1) + inner(x);`n}`nfunction mixed(a) { const b = a + 1;`n  return b;`n}`n"
})
$rBadIdent = QAdv "apply" @{ path = "js/r2_ast.js"; symbol = "target"; rename = "123invalid" }
$rGoodAst = QAdv "apply" @{
    path = "js/r2_ast.js"
    edits = @(
        @{ symbol = "target"; rename = "computed" },
        @{ symbol = "mixed"; body = "return a * 10;" }
    )
}
$r2AstText = [System.IO.File]::ReadAllText((Join-Path $advRoot "js\r2_ast.js"))
Check "R2-11: JS rename skips regex literal and shadowed param, rejects bad identifier, and handles mixed-line body replacement" ((-not $rBadIdent.ok) -and $rGoodAst.ok -and $r2AstText.Contains("/target/g") -and $r2AstText.Contains("(target) => target + 1") -and $r2AstText.Contains("return computed(x - 1)") -and $r2AstText.Contains("function mixed(a) {") -and $r2AstText.Contains("return a * 10;")) @{ bad = $rBadIdent; good = $rGoodAst; text = $r2AstText }

# R2-12: contract enforcement on delete and conflicting contract keys
$rConflictingContract = QAdv "apply" @{ path = "reb_check.py"; contract = @{ max_lines_changed = 5; max_changed_lines = 10 }; edits = @(@{ find = "b = 2"; replace = "b = 3" }) }
$rContractDelete = QAdv "apply" @{ path = "reb_check.py"; delete = $true; contract = @{ forbid_delete = $true } }
Check "R2-12: conflicting contract aliases fail with contract_bad and forbid_delete blocks file deletion" ((-not $rConflictingContract.ok) -and $rConflictingContract.error.code -eq "contract_bad" -and (-not $rContractDelete.ok) -and $rContractDelete.error.code -eq "contract_violation") @{ conflictKey = $rConflictingContract; delBlock = $rContractDelete }

# R2-15: shared max_bytes in read and multiple refs per line + relative import matching in impact
$rImpSeed = QAdv "apply" @{
    files = @(
        @{ path = "imp/lib.mjs"; mode = "upsert"; lines = @('export function calc(v) {', '  return v + 1;', '}') },
        @{ path = "imp/use.mjs"; mode = "upsert"; lines = @("import { calc } from './lib.mjs';", 'export function run(x) {', '  const y = calc(x) + calc(x + 1);', '  return `${calc(y)}`;', '}') }
    )
}
$rSharedRead = QAdv "read" @{ paths = @("imp/lib.mjs", "imp/use.mjs"); max_bytes = 25 }
$rImpactRel = QAdv "impact" @{ symbol = "calc"; path = "imp/lib.mjs" }
Check "R2-15: read shares max_bytes with truncated:true, and impact finds multiple refs per line, template expr refs, and relative ./ dependents" ($rImpSeed.ok -and $rSharedRead.ok -and $rSharedRead.result.truncated -eq $true -and $rImpactRel.ok -and $rImpactRel.result.complete -eq $true -and $rImpactRel.result.references.Count -ge 4 -and ($rImpactRel.result.dependents -contains "imp/use.mjs")) @{ seed = $rImpSeed; read = $rSharedRead; impact = $rImpactRel }

# Q16 & Q33: Root-scoped session templates, root field in receipts, and job.write syntax checking
$altRoot = Join-Path $root "alt_root"
New-Item -ItemType Directory -Force -Path $altRoot | Out-Null
$rTplDef = QAdv "template.define" @{ name = "scoped/hello"; text = "hello {{name}}`n" }
$rTplOtherRoot = QAdv "template.render" @{ root = $altRoot; template = "scoped/hello"; vars = @{ name = "world" } }
$rJobBad = QAdv "job.write" @{ job = "j1"; path = "bad.py"; text = "def broken(:`n" }
Check "Q16/Q33: session templates are scoped to their defining root, receipts include root, and job.write enforces syntax checking" ($rTplDef.ok -and (-not $rTplOtherRoot.ok) -and $rTplOtherRoot.error.code -eq "tmpl_unknown" -and $rImpSeed.result.root.Length -gt 0 -and (-not $rJobBad.ok) -and $rJobBad.error.code -eq "check_failed") @{ tplDef = $rTplDef; tplOther = $rTplOtherRoot; jobBad = $rJobBad }

# R2-01 (external post-crash edit guard): recover_wal refuses to overwrite a file modified externally after a crash
$extWalFile = Join-Path $advRoot "wal_external_edit.txt"
[System.IO.File]::WriteAllText($extWalFile, "user-edited-after-crash`n", $utf8)
$oldSha = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($utf8.GetBytes("old-v1`n")))).Replace("-", "").ToLower()
$newSha = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($utf8.GetBytes("new-v2`n")))).Replace("-", "").ToLower()
$extSnap = @{
    txn = "cafebabedeadbeef"
    files = @(
        @{ path = "wal_external_edit.txt"; status = "replaced"; old_text = "old-v1`n"; prev_sha256 = $oldSha; sha256 = $newSha }
    )
} | ConvertTo-Json -Compress -Depth 10
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\undo\cafebabedeadbeef.json"), $extSnap, $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), '{"txn":"cafebabedeadbeef","state":"publishing"}', $utf8)
$rExtWal = QAdv "apply" @{ path = "wal_after_ext.txt"; text = "should-block`n" }
$extStillIntact = ([System.IO.File]::ReadAllText($extWalFile) -eq "user-edited-after-crash`n")
Remove-Item -Force (Join-Path $advRoot ".qark\wal.json")
Remove-Item -Force (Join-Path $advRoot ".qark\undo\cafebabedeadbeef.json")
Check "R2-01 (external edit guard): recover_wal refuses to overwrite post-crash user edits when disk hash matches neither prev_sha256 nor sha256" ((-not $rExtWal.ok) -and $rExtWal.error.code -eq "recovery_required" -and $extStillIntact) @{ res = $rExtWal; intact = $extStillIntact }

# R3-01 / R3-02 / R3-03: WAL committed journal + idempotency finalization and missing replaced file guard
$r3MissingSnap = @{
    txn = "feedface12345678"
    files = @(
        @{ path = "wal_missing_target.txt"; status = "replaced"; old_text = "old`n"; prev_sha256 = $oldSha; sha256 = $newSha }
    )
} | ConvertTo-Json -Compress -Depth 10
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\undo\feedface12345678.json"), $r3MissingSnap, $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), '{"txn":"feedface12345678","state":"publishing"}', $utf8)
$r3WalMissingTarget = QAdv "apply" @{ path = "wal_after_missing.txt"; text = "blocked`n" }
Remove-Item -Force (Join-Path $advRoot ".qark\wal.json")
Remove-Item -Force (Join-Path $advRoot ".qark\undo\feedface12345678.json")
$r3SpecSha = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($utf8.GetBytes('{"idempotency_key":"r3-wal-idem","path":"r3_wal_idem.txt","text":"ok\n"}')))).Replace("-", "").ToLower()
$r3IdemKeySha = ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($utf8.GetBytes("r3-wal-idem")))).Replace("-", "").ToLower()
$r3JournalLine = '{"v":2,"event":"transaction.committed","ts_ms":1700000000000,"txn":"1122334455667788","spec_sha256":"' + $r3SpecSha + '","check_policy":"strict","validation_complete":false,"created":1,"replaced":0,"deleted":0,"files":[{"path":"r3_wal_idem.txt","status":"created","sha256":"' + $newSha + '","bytes":3,"lines":1}]}' + "`n"
$r3IdemBuf = '{"spec_sha256":"' + $r3SpecSha + '","result":{"txn":"1122334455667788","ready":true,"applied":true,"dry_run":false,"validation":"ok","validation_complete":false,"summary":{"total":1,"created":1,"replaced":0,"unchanged":0,"deleted":0,"bytes":3},"checks":{"ok":0,"skipped":1,"failed":0,"errors":0},"files":[{"path":"r3_wal_idem.txt","status":"created","bytes":3,"lines":1,"sha256":"' + $newSha + '"}]}}'
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\undo\1122334455667788.json"), '{"txn":"1122334455667788","prev_txn":"","files":[{"path":"r3_wal_idem.txt","status":"created","sha256":"' + $newSha + '"}]}', $utf8)
$r3CommittedWal = @{
    txn = "1122334455667788"
    state = "committed"
    journal_line = $r3JournalLine
    idem_rel = ".qark/idempotency/$r3IdemKeySha.json"
    idem_buf = $r3IdemBuf
} | ConvertTo-Json -Compress -Depth 10
[System.IO.File]::AppendAllText((Join-Path $advRoot ".qark\journal.ndjson"), $r3JournalLine, $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), $r3CommittedWal, $utf8)
$r3AfterCommitted = QAdv "apply" @{ path = "r3_trigger.txt"; text = "go`n" }
$journalContent = [System.IO.File]::ReadAllText((Join-Path $advRoot ".qark\journal.ndjson"))
$txnMatches = ([regex]::Matches($journalContent, '"txn":"1122334455667788"')).Count
$idemPersisted = Test-Path (Join-Path $advRoot ".qark\idempotency\$r3IdemKeySha.json")
Check "R3-01/R3-02/R3-03: recover_wal refuses missing replaced target, deduplicates committed journal line, and persists committed idempotency receipt" ((-not $r3WalMissingTarget.ok) -and $r3WalMissingTarget.error.code -eq "recovery_required" -and $r3AfterCommitted.ok -and $txnMatches -eq 1 -and $idemPersisted) @{ miss = $r3WalMissingTarget; after = $r3AfterCommitted; matches = $txnMatches; idem = $idemPersisted }

# R3-04: custom .qark/checks.json failure on .json/.toml is never overwritten by native JSON/TOML checker
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\checks.json"), '{"json":["node","-e","process.exit(1)"]}', $utf8)
$r3CustomJsonFail = QAdv "apply" @{ path = "strict_cfg.json"; text = '{"valid":true}' + "`n" }
Remove-Item -Force (Join-Path $advRoot ".qark\checks.json")
Check "R3-04: custom .qark/checks.json failure on .json is not overwritten by native JSON checker" ((-not $r3CustomJsonFail.ok) -and $r3CustomJsonFail.error.code -eq "check_failed") $r3CustomJsonFail

# R3-05: delete-only batch under strict policy reports validation_complete: true
[void](QAdv "apply" @{ path = "del_complete.py"; text = "x = 1`n" })
$r3DelComplete = QAdv "apply" @{ path = "del_complete.py"; delete = $true }
Check "R3-05: delete-only batch under strict check policy reports validation_complete:true" ($r3DelComplete.ok -and $r3DelComplete.result.validation_complete -eq $true) $r3DelComplete

# R3-06 & R3-13: multi-step undo/redo stack, out-of-order undo refusal without force, steps bounds, and force_delete composition
$r3A = QAdv "apply" @{ path = "seq_a.txt"; text = "A1`n" }
$r3B = QAdv "apply" @{ path = "seq_b.txt"; text = "B1`n" }
$r3OutOrder = QAdv "undo" @{ txn = $r3A.result.txn }
$r3BadSteps = QAdv "undo" @{ steps = 99 }
$r3UndoB = QAdv "undo" @{}
$r3UndoA = QAdv "undo" @{}
$r3RedoA = QAdv "redo" @{}
$r3RedoB = QAdv "redo" @{}
$seqAOk = (Test-Path (Join-Path $advRoot "seq_a.txt")) -and ([System.IO.File]::ReadAllText((Join-Path $advRoot "seq_a.txt")) -eq "A1`n")
$seqBOk = (Test-Path (Join-Path $advRoot "seq_b.txt")) -and ([System.IO.File]::ReadAllText((Join-Path $advRoot "seq_b.txt")) -eq "B1`n")
[void](QAdv "apply" @{ path = "force_ephemeral.txt"; text = "v1`n" })
[void](QAdv "apply" @{ path = "force_ephemeral.txt"; delete = $true })
$r3ForceUndo2 = QAdv "undo" @{ steps = 2; force = $true }
$forceEphAbsent = -not (Test-Path (Join-Path $advRoot "force_ephemeral.txt"))
Check "R3-06/R3-13: multi-step undo/redo stack preserves both transactions, out-of-order undo requires force, steps>32 fails with spec_range, and force undo(steps:2) across create->delete leaves file absent" ((-not $r3OutOrder.ok) -and $r3OutOrder.error.code -eq "undo_not_latest" -and (-not $r3BadSteps.ok) -and $r3BadSteps.error.code -eq "spec_range" -and $r3UndoB.ok -and $r3UndoA.ok -and $r3RedoA.ok -and $r3RedoB.ok -and $seqAOk -and $seqBOk -and $r3ForceUndo2.ok -and $forceEphAbsent) @{ outOrder = $r3OutOrder; badSteps = $r3BadSteps; uB = $r3UndoB; uA = $r3UndoA; rA = $r3RedoA; rB = $r3RedoB; fU2 = $r3ForceUndo2; absent = $forceEphAbsent }

# R3-07: validator that mutates staged candidate file fails closed with checker_error
$r3MutateStage = QAdv "apply" @{
    path = "mutated_candidate.py"
    text = "x = 1`n"
    validate = @("python", "-c", "open('mutated_candidate.py', 'w').write('x = 999\n')")
}
Check "R3-07: validator mutating staged candidate file fails closed with checker_error" ((-not $r3MutateStage.ok) -and $r3MutateStage.error.code -eq "checker_error") $r3MutateStage

# R3-08: JS regex after return, Python default argument value, and whole-symbol replacement with trailing code
[void](QAdv "apply" @{
    path = "js/r3_regex.js"
    mode = "upsert"
    text = "function target(s) {`n  return /target/.test(s) ? target(s.slice(1)) : 0;`n}`nfunction repMe() { return 1; } const keep = 2;`n"
})
$r3JsEdit = QAdv "apply" @{
    path = "js/r3_regex.js"
    edits = @(
        @{ symbol = "target"; rename = "checkStr" },
        @{ symbol = "repMe"; replace = "function repMe() { return 42; }" }
    )
}
$r3JsText = [System.IO.File]::ReadAllText((Join-Path $advRoot "js\r3_regex.js"))
[void](QAdv "apply" @{
    path = "py_default.py"
    mode = "upsert"
    text = "def target(x):`n    return x + 1`n`ndef wrapper(cb=target):`n    return cb(target(2))`n"
})
$r3PyRename = QAdv "apply" @{ path = "py_default.py"; symbol = "target"; rename = "compute" }
$r3PyText = [System.IO.File]::ReadAllText((Join-Path $advRoot "py_default.py"))
Check "R3-08: JS rename skips regex after return, whole-symbol replace preserves trailing code on line, and Python rename updates default arg references" ($r3JsEdit.ok -and $r3JsText.Contains("return /target/.test(s) ? checkStr(") -and $r3JsText.Contains("const keep = 2;") -and $r3PyRename.ok -and $r3PyText.Contains("def wrapper(cb=compute):") -and $r3PyText.Contains("return cb(compute(2))")) @{ jsEdit = $r3JsEdit; jsText = $r3JsText; pyRename = $r3PyRename; pyText = $r3PyText }

# R3-09: UTF-8 BOM in package.json is respected by check.cjs
$r3BomEsm = QAdv "apply" @{
    files = @(
        @{ path = "bom_pkg/package.json"; text = ([char]0xFEFF) + '{"type":"module"}' + "`n" },
        @{ path = "bom_pkg/index.js"; text = "if (require.main === module) { return; }`n" }
    )
}
Check "R3-09: UTF-8 BOM in package.json is stripped so type:module is enforced" ((-not $r3BomEsm.ok) -and $r3BomEsm.error.code -eq "check_failed") $r3BomEsm

# R3-11: impact template literal tail after ${...}, same-line recursive call, and directory index import
[void](QAdv "apply" @{
    files = @(
        @{ path = "imp2/lib/index.mjs"; mode = "upsert"; text = "export function f(n) { return n ? f(n - 1) : 0; }`n" },
        @{ path = "imp2/caller.mjs"; mode = "upsert"; text = "import { f } from './lib';`nexport const msg = ``${1} f is not a call here`` + f(3);`n" }
    )
})
$r3Imp = QAdv "impact" @{ symbol = "f"; path = "imp2/lib/index.mjs" }
$impCallerRefs = @($r3Imp.result.references | Where-Object { $_.path -eq "imp2/caller.mjs" })
$impSelfRefs = @($r3Imp.result.references | Where-Object { $_.path -eq "imp2/lib/index.mjs" })
Check "R3-11: impact ignores word in template literal text after `${...}, records same-line recursive ref, and resolves ./lib to lib/index.mjs" ($r3Imp.ok -and $impSelfRefs.Count -eq 1 -and $impCallerRefs.Count -eq 2 -and ($r3Imp.result.dependents -contains "imp2/caller.mjs")) @{ imp = $r3Imp; self = $impSelfRefs; caller = $impCallerRefs }

# R3-12: conflicting edit operations or contract+scope keys fail closed
$r3ConflictEdit = QAdv "apply" @{ path = "py_default.py"; edits = @(@{ find = "compute"; replace = "c"; lines = "1:1" }) }
$r3ConflictSym = QAdv "apply" @{ path = "py_default.py"; edits = @(@{ symbol = "compute"; rename = "c2"; body = "return 0" }) }
$r3ConflictContractScope = QAdv "apply" @{ path = "py_default.py"; contract = @{ max_lines_changed = 5 }; scope = @{ max_lines_changed = 5 }; edits = @(@{ find = "compute"; replace = "c" }) }
Check "R3-12: conflicting edit operations fail with edit_bad and simultaneous contract+scope fails with contract_bad" ((-not $r3ConflictEdit.ok) -and $r3ConflictEdit.error.code -eq "edit_bad" -and (-not $r3ConflictSym.ok) -and $r3ConflictSym.error.code -eq "edit_bad" -and (-not $r3ConflictContractScope.ok) -and $r3ConflictContractScope.error.code -eq "contract_bad") @{ e1 = $r3ConflictEdit; e2 = $r3ConflictSym; cs = $r3ConflictContractScope }

# R3-14: template.define with persist:true and dry_run:true fails with dry_run_persist
$r3DryPersist = QAdv "template.define" @{ name = "no_persist"; text = "hi {{x}}`n"; persist = $true; dry_run = $true }
Check "R3-14: template.define rejects persist:true with dry_run:true (dry_run_persist)" ((-not $r3DryPersist.ok) -and $r3DryPersist.error.code -eq "dry_run_persist") $r3DryPersist

# R06: strict CAS expect precondition on identical content & precondition_matched receipt field
$r4CasInit = QAdv "apply" @{ path = "cas_noop.txt"; mode = "upsert"; text = "same-body`n" }
$casSha = $r4CasInit.result.files[0].sha256
$staleSha = "0000000000000000000000000000000000000000000000000000000000000000"
$r4CasStale = QAdv "apply" @{ path = "cas_noop.txt"; mode = "upsert"; expect = $staleSha; text = "same-body`n" }
$r4CasMatch = QAdv "apply" @{ path = "cas_noop.txt"; mode = "upsert"; expect = $casSha; text = "same-body`n" }
Check "R06: stale expect fails closed with conflict even when content is identical, and matched expect emits precondition_matched:true" ((-not $r4CasStale.ok) -and $r4CasStale.error.code -eq "conflict" -and $r4CasStale.error.files[0].reason -eq "stale" -and $r4CasMatch.ok -and $r4CasMatch.result.files[0].status -eq "unchanged" -and $r4CasMatch.result.files[0].precondition_matched -eq $true) @{ stale = $r4CasStale; match = $r4CasMatch }

# R04 & R10: durable:true, strict_spec:true, and journal v2 schema (ts_ms, created, replaced, deleted)
$r4Durable = QAdv "apply" @{ path = "durable_doc.txt"; mode = "upsert"; durable = $true; strict_spec = $true; text = "durable-ok`n" }
$r4StrictBogus = QAdv "apply" @{ path = "durable_doc.txt"; mode = "upsert"; strict_spec = $true; bogus_field = 123; text = "durable-ok`n" }
$advJournalLines = [System.IO.File]::ReadAllLines((Join-Path $advRoot ".qark\journal.ndjson"))
$lastJournalObj = $advJournalLines[$advJournalLines.Count - 1] | ConvertFrom-Json
Check "R04/R10: durable:true emits durable receipt, strict_spec:true rejects unknown keys with spec_unknown_key, and journal v2 includes ts_ms/created/replaced/deleted" ($r4Durable.ok -and $r4Durable.result.durable -eq $true -and (-not $r4StrictBogus.ok) -and $r4StrictBogus.error.code -eq "spec_unknown_key" -and $lastJournalObj.v -eq 2 -and $null -ne $lastJournalObj.ts_ms -and $lastJournalObj.created -eq 1 -and $lastJournalObj.replaced -eq 0 -and $lastJournalObj.deleted -eq 0) @{ durable = $r4Durable; strict = $r4StrictBogus; journal = $lastJournalObj }

# R05, F01, F03, F05: explicit perm:0 (000) fails closed with path_unreadable without mode widening, and perm changes are preserved and checked across undo/redo
$r4PermRw = QAdv "apply" @{ files = @(@{ path = "perm_rw.txt"; mode = "upsert"; perm = 384; text = "rw-perm`n" }) }
$r4PermEx = QAdv "apply" @{ files = @(@{ path = "perm_rw.txt"; mode = "replace"; executable = $true; text = "rw-perm`n" }) }
$permExSnap = Get-Content (Join-Path $advRoot ".qark\undo\$($r4PermEx.result.txn).json") -Raw | ConvertFrom-Json
$r4PermUndo = QAdv "undo" @{}
$r4PermRedo = QAdv "redo" @{}
$r4PermDel = QAdv "apply" @{ path = "perm_rw.txt"; delete = $true }
$r4Perm0 = QAdv "apply" @{ files = @(@{ path = "perm_zero.txt"; mode = "upsert"; perm = 0; text = "zero-perm`n" }) }
$permSnap = Get-Content (Join-Path $advRoot ".qark\undo\$($r4Perm0.result.txn).json") -Raw | ConvertFrom-Json
$r4Perm0Dry = QAdv "apply" @{ path = "perm_zero.txt"; mode = "upsert"; dry_run = $true; text = "next`n" }
$r4Perm0Write = QAdv "apply" @{ path = "perm_zero.txt"; mode = "upsert"; text = "next`n" }
[System.IO.File]::Delete((Join-Path $advRoot "perm_zero.txt"))
Check "R05/F01/F03: explicit perm:0 (000) is recorded in snapshot and fails closed with path_unreadable on dry_run/apply without widening permissions, and same-content executable perm change is preserved across undo/redo" ($r4PermRw.ok -and $r4PermEx.ok -and $r4PermEx.result.replaced -eq 1 -and $permExSnap.files[0].old_perm -eq 384 -and $r4PermUndo.ok -and $r4PermRedo.ok -and $r4PermDel.ok -and $r4Perm0.ok -and $permSnap.files[0].has_target_perm -eq $true -and $permSnap.files[0].target_perm -eq 0 -and $permSnap.files[0].published_perm -eq 0 -and $r4Perm0Dry.ok -and $r4Perm0Dry.result.ready -eq $false -and $r4Perm0Dry.result.files[0].reason -eq "path_unreadable" -and (-not $r4Perm0Write.ok) -and $r4Perm0Write.error.code -eq "conflict" -and $r4Perm0Write.error.files[0].reason -eq "path_unreadable") @{ rw = $r4PermRw; ex = $r4PermEx; undo = $r4PermUndo; redo = $r4PermRedo; p0 = $r4Perm0; dry = $r4Perm0Dry; write = $r4Perm0Write }

# R03 & F04: exact-prefix torn journal tail is repaired in-place, while non-prefix tail, minimal schema, payload mismatch, duplicate txn, trailing garbage after matched txn, and interior corruption all fail closed
$tornTxn = "9999888877776666"
$fullJLine = "{`"v`":2,`"event`":`"transaction.committed`",`"ts_ms`":1700000000000,`"txn`":`"$tornTxn`",`"spec_sha256`":`"$casSha`",`"check_policy`":`"strict`",`"validation_complete`":true,`"created`":1,`"replaced`":0,`"deleted`":0,`"files`":[{`"path`":`"torn.txt`",`"status`":`"created`",`"sha256`":`"$casSha`"}]}"
$tornPrefix = $fullJLine.Substring(0, 95)
$journalFile = Join-Path $advRoot ".qark\journal.ndjson"
$existingJournal = [System.IO.File]::ReadAllText($journalFile)
[System.IO.File]::WriteAllText($journalFile, $existingJournal + $tornPrefix, $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot "torn.txt"), "same-body`n", $utf8)
$tornSnapJson = @{
    v = 1; txn = $tornTxn; prev_txn = $r4Perm0.result.txn; spec_sha256 = $casSha;
    files = @(@{ path = "torn.txt"; status = "created"; existed = $false; sha256 = $casSha; perm = 0; target_perm = 420; published_perm = 420; has_target_perm = $true; data_hex = "73616d652d626f64790a" })
} | ConvertTo-Json -Compress -Depth 5
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\undo\$tornTxn.json"), $tornSnapJson, $utf8)
$tornWalJson = @{ v = 1; op = "apply"; state = "committed"; durable = $true; txn = $tornTxn; has_latest = $true; latest_txn = $tornTxn; journal_line = ($fullJLine + "`n") } | ConvertTo-Json -Compress
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), $tornWalJson, $utf8)
$r4RecoverTorn = QAdv "apply" @{ path = "after_torn.txt"; mode = "upsert"; text = "ok`n" }
$repairedLines = @([System.IO.File]::ReadAllLines($journalFile) | Where-Object { $_.Contains($tornTxn) })
$repairedParsed = $null
try { $repairedParsed = $repairedLines[0] | ConvertFrom-Json } catch {}
# F04-a: non-prefix torn tail that still contains txn substring must fail closed
[System.IO.File]::WriteAllText($journalFile, $existingJournal + "{`"garbage`":1,`"txn`":`"$tornTxn`"", $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), $tornWalJson, $utf8)
$r4NonPrefixTail = QAdv "apply" @{ path = "after_corrupt.txt"; mode = "upsert"; text = "no`n" }
# F04-b: minimal {"txn":"..."} line missing required schema fields must fail closed
[System.IO.File]::WriteAllText($journalFile, $existingJournal + "{`"txn`":`"$tornTxn`"}`n", $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), $tornWalJson, $utf8)
$r4MinimalSchema = QAdv "apply" @{ path = "after_corrupt.txt"; mode = "upsert"; text = "no`n" }
# F04-c: payload mismatch on existing matching txn record must fail closed
$mismatchLine = $fullJLine.Replace('"created":1', '"created":99')
[System.IO.File]::WriteAllText($journalFile, $existingJournal + $mismatchLine + "`n", $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), $tornWalJson, $utf8)
$r4PayloadMismatch = QAdv "apply" @{ path = "after_corrupt.txt"; mode = "upsert"; text = "no`n" }
# F04-d: duplicate txn lines must fail closed
[System.IO.File]::WriteAllText($journalFile, $existingJournal + $fullJLine + "`n" + $fullJLine + "`n", $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), $tornWalJson, $utf8)
$r4DupTxn = QAdv "apply" @{ path = "after_corrupt.txt"; mode = "upsert"; text = "no`n" }
# F04-e: trailing incomplete line after an already-matched txn line must fail closed
[System.IO.File]::WriteAllText($journalFile, $existingJournal + $fullJLine + "`n" + $tornPrefix, $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), $tornWalJson, $utf8)
$r4TrailingAfterMatch = QAdv "apply" @{ path = "after_corrupt.txt"; mode = "upsert"; text = "no`n" }
# F04-f: interior journal corruption fails closed
[System.IO.File]::WriteAllText($journalFile, "{corrupt_interior_line`n" + $existingJournal + $fullJLine + "`n", $utf8)
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\wal.json"), $tornWalJson, $utf8)
$r4CorruptInterior = QAdv "apply" @{ path = "after_corrupt.txt"; mode = "upsert"; text = "no`n" }
# Restore clean journal and remove WAL
[System.IO.File]::WriteAllText($journalFile, $existingJournal, $utf8)
Remove-Item -Force (Join-Path $advRoot ".qark\wal.json") -ErrorAction SilentlyContinue
Check "R03/F04: exact-prefix torn journal tail is repaired in-place, while non-prefix tail, minimal schema, payload mismatch, duplicate txn, trailing garbage after matched txn, and interior corruption all fail closed with recovery_required" ($r4RecoverTorn.ok -and $repairedLines.Count -eq 1 -and $null -ne $repairedParsed -and $repairedParsed.txn -eq $tornTxn -and (-not $r4NonPrefixTail.ok) -and $r4NonPrefixTail.error.code -eq "recovery_required" -and (-not $r4MinimalSchema.ok) -and $r4MinimalSchema.error.code -eq "recovery_required" -and (-not $r4PayloadMismatch.ok) -and $r4PayloadMismatch.error.code -eq "recovery_required" -and (-not $r4DupTxn.ok) -and $r4DupTxn.error.code -eq "recovery_required" -and (-not $r4TrailingAfterMatch.ok) -and $r4TrailingAfterMatch.error.code -eq "recovery_required" -and (-not $r4CorruptInterior.ok) -and $r4CorruptInterior.error.code -eq "recovery_required") @{ rec = $r4RecoverTorn; nonPrefix = $r4NonPrefixTail; minSchema = $r4MinimalSchema; mismatch = $r4PayloadMismatch; dup = $r4DupTxn; trailing = $r4TrailingAfterMatch; corrupt = $r4CorruptInterior }

# F05: require_expect enforces caller-supplied expect on edits, move, and replace, and --require-expect CLI flag enforces it session-wide
[void](QAdv "apply" @{ path = "req_exp_target.txt"; mode = "upsert"; text = "line1`n" })
$r5EditsNoExpect = QAdv "apply" @{ require_expect = $true; path = "req_exp_target.txt"; edits = @(@{ find = "line1"; replace = "line2" }) }
$r5MoveNoExpect = QAdv "apply" @{ require_expect = $true; path = "req_exp_moved.txt"; move = "req_exp_target.txt" }
Check "F05: require_expect:true rejects edits and move without caller-supplied expect" ((-not $r5EditsNoExpect.ok) -and $r5EditsNoExpect.error.code -eq "expect_required" -and (-not $r5MoveNoExpect.ok) -and $r5MoveNoExpect.error.code -eq "expect_required") @{ edits = $r5EditsNoExpect; move = $r5MoveNoExpect }

# P2 #4: glob with per-path expect map satisfies require_expect, while missing/partial/stale expect maps fail closed
$gSeed = QAdv "apply" @{ files = @(
    @{ path = "gexp/one.py"; mode = "create"; text = "k = 1`n" },
    @{ path = "gexp/two.py"; mode = "create"; text = "k = 1`n" }
) }
$shaOne = $gSeed.result.files[0].sha256
$shaTwo = $gSeed.result.files[1].sha256
$gNoExp = QAdv "apply" @{ require_expect = $true; files = @(@{ glob = "gexp/*.py"; edits = @(@{ find = "k = 1"; replace = "k = 2" }) }) }
$gPartExp = QAdv "apply" @{ require_expect = $true; files = @(@{ glob = "gexp/*.py"; expect = @{ "gexp/one.py" = $shaOne }; edits = @(@{ find = "k = 1"; replace = "k = 2" }) }) }
$gStaleExp = QAdv "apply" @{ require_expect = $true; files = @(@{ glob = "gexp/*.py"; expect = @{ "gexp/one.py" = $shaOne; "gexp/two.py" = ("0" * 64) }; edits = @(@{ find = "k = 1"; replace = "k = 2" }) }) }
$gOkExp = QAdv "apply" @{ require_expect = $true; files = @(@{ glob = "gexp/*.py"; expect = @{ "gexp/one.py" = $shaOne; "gexp/two.py" = $shaTwo }; edits = @(@{ find = "k = 1"; replace = "k = 2" }) }) }
Check "P2 #4: glob per-path expect map satisfies require_expect while missing, partial, or stale expect maps fail closed" ($gSeed.ok -and (-not $gNoExp.ok) -and $gNoExp.error.code -eq "expect_required" -and (-not $gPartExp.ok) -and $gPartExp.error.code -eq "expect_required" -and (-not $gStaleExp.ok) -and $gStaleExp.error.code -eq "stale" -and $gOkExp.ok -and $gOkExp.result.replaced -eq 2) @{ noExp = $gNoExp; partExp = $gPartExp; staleExp = $gStaleExp; okExp = $gOkExp }

$wadv.StandardInput.Close()
[void]$wadv.WaitForExit(5000)

# P1 #3: Real in-flight transaction kill at deterministic barriers (apply_publishing, apply_committed, undo_publishing, undo_committed, redo_publishing, redo_committed), proving lock contention and double-restart idempotent recovery
$barrierScript = Join-Path $advRoot "test-barriers.mjs"
[System.IO.File]::WriteAllText($barrierScript, @"
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const qarkBin = $(ConvertTo-Json $Qark);
const ws = $(ConvertTo-Json $advRoot);
const walPath = path.join(ws, '.qark', 'wal.json');

function callOne(op, args, extra = []) {
  const res = spawnSync(qarkBin, ['--headless', '--stdio', '--root', ws, ...extra], {
    input: JSON.stringify({ id: 1, op, args }) + '\n',
    encoding: 'utf8',
    timeout: 20000,
  });
  if (res.status !== 0) throw new Error('exit ' + res.status + ': ' + res.stderr);
  return JSON.parse(res.stdout.trim().split(/\r?\n/)[0]);
}

async function killAtBarrier(stage, op, args) {
  const child = spawn(qarkBin, ['--headless', '--stdio', '--root', ws, '--pause-at', stage], {
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  let errBuf = '';
  await new Promise((resolve, reject) => {
    const t = setTimeout(() => reject(new Error('timeout at ' + stage + ': ' + errBuf)), 15000);
    child.stderr.on('data', (c) => {
      errBuf += c.toString('utf8');
      if (errBuf.includes('"barrier":"' + stage + '"')) {
        clearTimeout(t);
        resolve();
      }
    });
    child.on('error', (e) => { clearTimeout(t); reject(e); });
    child.stdin.write(JSON.stringify({ id: 1, op, args }) + '\n');
  });
  if (!fs.existsSync(walPath)) throw new Error('missing wal at ' + stage);
  const wal = JSON.parse(fs.readFileSync(walPath, 'utf8'));
  const wantState = stage.endsWith('_publishing') ? 'publishing' : 'committed';
  if (wal.state !== wantState) throw new Error('bad wal state ' + wal.state);
  const contend = callOne('apply', { path: 'contend.txt', mode: 'upsert', text: 'x\n' }, ['--lock-timeout-ms', '50']);
  if (contend.ok || contend.error.code !== 'locked') throw new Error('expected locked at ' + stage);
  child.kill('SIGKILL');
  await new Promise((resolve) => child.once('exit', resolve));
}

const specPub = {
  idempotency_key: 'ps-inflight-pub',
  durable: true,
  files: [{ path: 'inflight_ps/nested/a.txt', mode: 'create', text: 'v1\n' }],
};
await killAtBarrier('apply_publishing', 'apply', specPub);
const rPub1 = callOne('apply', specPub);
const rPub2 = callOne('apply', specPub);
if (!rPub1.ok || rPub1.result.replayed || !rPub2.ok || !rPub2.result.replayed) throw new Error('apply_publishing retry failed');

const specCom = {
  idempotency_key: 'ps-inflight-com',
  durable: true,
  files: [{ path: 'inflight_ps/nested/a.txt', mode: 'replace', text: 'v2\n' }],
};
await killAtBarrier('apply_committed', 'apply', specCom);
const rCom1 = callOne('apply', specCom);
const rCom2 = callOne('apply', specCom);
if (!rCom1.ok || !rCom1.result.replayed || !rCom2.ok || !rCom2.result.replayed) throw new Error('apply_committed retry failed');

await killAtBarrier('undo_publishing', 'undo', { durable: true });
const rUndoPub = callOne('undo', { durable: true });
if (!rUndoPub.ok || fs.readFileSync(path.join(ws, 'inflight_ps/nested/a.txt'), 'utf8') !== 'v1\n') throw new Error('undo_publishing failed');
if (!callOne('redo', { durable: true }).ok) throw new Error('redo prep failed');

await killAtBarrier('undo_committed', 'undo', { durable: true });
if (!callOne('apply', { path: 'inflight_ps/noop.txt', mode: 'upsert', text: 'ok\n' }).ok) throw new Error('undo_committed rec failed');
if (fs.readFileSync(path.join(ws, 'inflight_ps/nested/a.txt'), 'utf8') !== 'v1\n') throw new Error('undo_committed content mismatch');

if (!callOne('apply', { durable: true, files: [{ path: 'inflight_ps/nested/a.txt', mode: 'replace', text: 'v2\n' }] }).ok) throw new Error('reapply v2 failed');
if (!callOne('undo', { durable: true }).ok) throw new Error('clean undo failed');

await killAtBarrier('redo_publishing', 'redo', { durable: true });
const rRedoPub = callOne('redo', { durable: true });
if (!rRedoPub.ok || fs.readFileSync(path.join(ws, 'inflight_ps/nested/a.txt'), 'utf8') !== 'v2\n') throw new Error('redo_publishing failed');

if (!callOne('undo', { durable: true }).ok) throw new Error('undo before redo_committed failed');
await killAtBarrier('redo_committed', 'redo', { durable: true });
if (!callOne('apply', { path: 'inflight_ps/noop.txt', mode: 'upsert', text: 'ok\n' }).ok) throw new Error('redo_committed rec failed');
if (fs.readFileSync(path.join(ws, 'inflight_ps/nested/a.txt'), 'utf8') !== 'v2\n') throw new Error('redo_committed content mismatch');

console.log('BARRIERS_OK');
"@, $utf8)
$barrierOut = & node $barrierScript 2>&1
Check "P1 #3: in-flight SIGKILL across apply/undo/redo publishing and committed barriers proves lock contention, double-restart recovery, and idempotency_key replay" ($LASTEXITCODE -eq 0 -and ($barrierOut -join "`n").Contains("BARRIERS_OK")) $barrierOut

# R09: --no-custom-exec refuses validate commands, project.validate, and .qark/checks.json custom checkers with exec_forbidden
$wnoexec = Start-Worker @("--headless", "--stdio", "--root", "`"$advRoot`"", "--no-custom-exec")
$wnoexec.StandardInput.WriteLine((@{ id = 1; op = "apply"; args = @{ path = "noexec.txt"; mode = "upsert"; text = "hi`n"; validate = @("node", "-e", "process.exit(0)") } } | ConvertTo-Json -Compress -Depth 10))
$rNoExecVal = (Read-Reply $wnoexec "noexec-validate") | ConvertFrom-Json
$wnoexec.StandardInput.WriteLine((@{ id = 2; op = "project.validate"; args = @{ command = @("node", "-e", "process.exit(0)") } } | ConvertTo-Json -Compress -Depth 10))
$rNoExecProj = (Read-Reply $wnoexec "noexec-proj") | ConvertFrom-Json
[System.IO.File]::WriteAllText((Join-Path $advRoot ".qark\checks.json"), '{"txt":["node","-e","process.exit(0)"]}', $utf8)
$wnoexec.StandardInput.WriteLine((@{ id = 3; op = "apply"; args = @{ path = "noexec.txt"; mode = "upsert"; text = "hi`n" } } | ConvertTo-Json -Compress -Depth 10))
$rNoExecCustom = (Read-Reply $wnoexec "noexec-custom") | ConvertFrom-Json
Remove-Item -Force (Join-Path $advRoot ".qark\checks.json") -ErrorAction SilentlyContinue
$wnoexec.StandardInput.Close()
[void]$wnoexec.WaitForExit(5000)
Check "R09: --no-custom-exec refuses validate command, project.validate, and .qark/checks.json with exec_forbidden" ((-not $rNoExecVal.ok) -and $rNoExecVal.error.code -eq "exec_forbidden" -and (-not $rNoExecProj.ok) -and $rNoExecProj.error.code -eq "exec_forbidden" -and (-not $rNoExecCustom.ok) -and $rNoExecCustom.error.code -eq "checker_error" -and $rNoExecCustom.error.checker_diagnostics.category -eq "exec_forbidden") @{ val = $rNoExecVal; proj = $rNoExecProj; custom = $rNoExecCustom }

# R2-07 & F05: --require-check refuses per-file check:false, and --require-expect refuses unpinned modification of existing file
$wreq = Start-Worker @("--headless", "--stdio", "--root", "`"$advRoot`"", "--require-check", "--require-expect")
$wreq.StandardInput.WriteLine((@{ id = 1; op = "apply"; args = @{ files = @(@{ path = "bypass.js"; text = "const x = ;`n"; check = $false }) } } | ConvertTo-Json -Compress -Depth 10))
$rReqBypass = (Read-Reply $wreq "require-check") | ConvertFrom-Json
$wreq.StandardInput.WriteLine((@{ id = 2; op = "apply"; args = @{ path = "req_exp_target.txt"; mode = "upsert"; text = "unpinned`n" } } | ConvertTo-Json -Compress -Depth 10))
$rReqExpCli = (Read-Reply $wreq "require-expect-cli") | ConvertFrom-Json
$wreq.StandardInput.Close()
[void]$wreq.WaitForExit(5000)
Check "R2-07/F05: --require-check refuses per-file check:false bypass and --require-expect refuses unpinned modification of existing file" ((-not $rReqBypass.ok) -and $rReqBypass.error.code -eq "check_unavailable" -and (-not $rReqExpCli.ok) -and $rReqExpCli.error.code -eq "expect_required") @{ chk = $rReqBypass; exp = $rReqExpCli }

# Q32 & R3-10: Official QarkSession client backpressure listener cleanup and clean child exit rejection
$clientTestScript = Join-Path $advRoot "test-client.mjs"
$qarkSessionUrl = ([System.Uri](Join-Path $Repo "scripts\client\qark-session.mjs")).AbsoluteUri
[System.IO.File]::WriteAllText($clientTestScript, @"
import { QarkSession } from '$qarkSessionUrl';
const session = new QarkSession({ bin: $(ConvertTo-Json $Qark), root: $(ConvertTo-Json $advRoot) });
const info = await session.info();
if (!info || info.protocol !== 2) process.exit(2);
const pad = 'x'.repeat(32768);
await Promise.all(Array.from({ length: 20 }, () => session.request('session.info', { pad })));
if (session.proc.listenerCount('exit') > 2 || session.proc.stdin.listenerCount('drain') > 1) process.exit(5);
session.proc.kill();
try {
  await session.request('ping', {});
  process.exit(3);
} catch (err) {
  if (err.code === 'QARK_PROCESS_EXITED' || err.code === 'QARK_SESSION_CLOSED') {
    console.log('CLIENT_OK');
    process.exit(0);
  }
  process.exit(4);
}
"@, $utf8)
$clientOut = & node $clientTestScript 2>&1
Check "Q32/R3-10: official QarkSession client bounds listeners under backpressure and rejects requests cleanly on child exit" ($LASTEXITCODE -eq 0 -and ($clientOut -join "`n").Contains("CLIENT_OK")) $clientOut

# Native in-process Mach syntax checker (works without mach.toml and under --no-custom-exec)
$wmach = Start-Worker @("--headless", "--stdio", "--root", "`"$advRoot`"", "--no-custom-exec")
$wmach.StandardInput.WriteLine((@{ id = 1; op = "session.info"; args = @{} } | ConvertTo-Json -Compress))
$rMachInfo = (Read-Reply $wmach "mach-info") | ConvertFrom-Json
$wmach.StandardInput.WriteLine((@{ id = 2; op = "apply"; args = @{ check = "required"; files = @(@{ path = "native_ok.mach"; mode = "create"; text = "#[cold]`npub fun add(a: i64, b: i64) i64 {`n    val x: u64 = a:~u64;`n    ret x::i64 + b;`n}`n" }) } } | ConvertTo-Json -Compress -Depth 10))
$rMachOk = (Read-Reply $wmach "mach-ok") | ConvertFrom-Json
$wmach.StandardInput.WriteLine((@{ id = 3; op = "apply"; args = @{ check = "required"; files = @(@{ path = "native_bad.mach"; mode = "create"; text = "pub fun broken() i64 {`n    val x: i64 = 1`n    ret x;`n}`n" }) } } | ConvertTo-Json -Compress -Depth 10))
$rMachBad = (Read-Reply $wmach "mach-bad") | ConvertFrom-Json
$wmach.StandardInput.Close()
[void]$wmach.WaitForExit(5000)
Check "Mach 8.18: native in-process Mach syntax checker reports mach:builtin, accepts valid Mach 8.18 syntax, and rejects broken syntax under --no-custom-exec" ($rMachInfo.ok -and $rMachInfo.result.checkers.mach -eq "builtin" -and $rMachOk.ok -and $rMachOk.result.checks.ok -eq 1 -and (-not $rMachBad.ok) -and $rMachBad.error.code -eq "check_failed" -and $rMachBad.error.files[0].line -eq 3) @{ info = $rMachInfo; ok = $rMachOk; bad = $rMachBad }

Remove-Item -Recurse -Force $root
Write-Host ""
if ($script:fail -gt 0) {
    Write-Host "$($script:fail) of $($script:count) checks failed"
    exit 1
}
Write-Host "all $($script:count) checks passed"
exit 0
