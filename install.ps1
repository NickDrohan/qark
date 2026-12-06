# Qark one-line installer (Windows) — DRAFT, prepared 2026-11-19, not yet added to the repo.
#
#   irm https://raw.githubusercontent.com/NickDrohan/qark/master/install.ps1 | iex
#
# Installs qark.exe (and qa.exe) into ${env:QARK_INSTALL_DIR} if set, else
# $env:LOCALAPPDATA\qark\bin, verifies the SHA256 from the release's
# SHA256SUMS, and checks the installed binary with `qark --version`.
# Requires PowerShell 5.1+ (ships with Windows).
$ErrorActionPreference = "Stop"

$Repo = "NickDrohan/qark"
$InstallDir = if ($env:QARK_INSTALL_DIR) { $env:QARK_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA "qark\bin" }
$Version = if ($args.Count -ge 1) { $args[0] } else { "latest" }

if ($Version -eq "latest") {
  $latest = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest"
  $Version = $latest.tag_name
  if (-not $Version) { throw "could not resolve the latest release (GitHub API)" }
}
$ver = $Version -replace '^v',''
$asset = "qark-$ver-windows-x86_64.zip"
$url = "https://github.com/$Repo/releases/download/$Version/$asset"

$tmp = Join-Path $env:TEMP ("qark-install-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
  $zipPath = Join-Path $tmp $asset
  Invoke-WebRequest -Uri $url -OutFile $zipPath -ErrorAction Stop
  $sums = (Invoke-WebRequest -Uri "https://github.com/$Repo/releases/download/$Version/SHA256SUMS" -UseBasicParsing).Content
  $expected = ($sums -split "`n" | Where-Object { $_ -match [regex]::Escape($asset) }) -replace " .*",""
  if (-not $expected) { throw "$asset not listed in SHA256SUMS" }
  $actual = (Get-FileHash $zipPath -Algorithm SHA256).Hash.ToLower()
  if ($actual -ne $expected.ToLower()) { throw "checksum mismatch for $asset" }

  Expand-Archive -Path $zipPath -DestinationPath $tmp -Force
  $staging = Get-ChildItem -Path $tmp -Directory -Filter "qark-*" | Select-Object -First 1
  if (-not $staging) { throw "unexpected archive layout" }
  New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
  Copy-Item (Join-Path $staging.FullName "qark.exe") (Join-Path $InstallDir "qark.exe") -Force
  Copy-Item (Join-Path $staging.FullName "qa.exe") (Join-Path $InstallDir "qa.exe") -Force

  & (Join-Path $InstallDir "qark.exe") --version
  Write-Host ""
  Write-Host "Installed qark $Version to $InstallDir"
  if (($env:PATH -split ";") -notcontains $InstallDir) {
    Write-Host "Add $InstallDir to your PATH, e.g.:"
    Write-Host "  [Environment]::SetEnvironmentVariable('PATH', `$env:PATH + ';$InstallDir', 'User')"
  }
} finally {
  Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
