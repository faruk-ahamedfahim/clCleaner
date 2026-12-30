# Safe, free, offline PowerShell launcher for clCLEANER Windows tests.
# Zero admin rights, zero downloads, zero registry or execution-policy changes.
# Usage: powershell -ExecutionPolicy Bypass -File tests\test_windows.ps1

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = Split-Path -Parent $ScriptDir
$TestSh = Join-Path $ScriptDir "test_windows.sh"

if (-not (Test-Path -LiteralPath $TestSh -PathType Leaf)) {
  Write-Error "Missing test script: $TestSh"
  exit 1
}

# Locate an existing free Bash runtime without downloading anything.
$BashExe = $null
$Candidates = @(
  "$env:ProgramFiles\Git\bin\bash.exe",
  "$env:ProgramFiles\Git\usr\bin\bash.exe",
  "${env:ProgramFiles(x86)}\Git\bin\bash.exe",
  "C:\msys64\usr\bin\bash.exe"
)

foreach ($Path in $Candidates) {
  if ($Path -and (Test-Path -LiteralPath $Path -PathType Leaf)) {
    $BashExe = $Path
    break
  }
}

if (-not $BashExe) {
  $Cmd = Get-Command bash -ErrorAction SilentlyContinue
  if ($Cmd -and $Cmd.Source) {
    $BashExe = $Cmd.Source
  }
}

if (-not $BashExe) {
  Write-Host "[warn] No Bash runtime found on this Windows machine." -ForegroundColor Yellow
  Write-Host "Install any free Bash runtime to run clCLEANER:"
  Write-Host "  - Git for Windows (recommended): winget install Git.Git"
  Write-Host "  - WSL (built-in on Windows 10/11): wsl --install"
  Write-Host "  - MSYS2: winget install MSYS2.MSYS2"
  exit 1
}

Write-Host "Using Bash: $BashExe"
Write-Host "Running safe offline Windows test suite..."
Push-Location -LiteralPath $RepoRoot
try {
  # Pass forward-slash relative path so Git Bash, MSYS2, and WSL all accept it cleanly.
  & $BashExe "tests/test_windows.sh"
  exit $LASTEXITCODE
}
finally {
  Pop-Location
}
