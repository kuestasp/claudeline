# claudeline installer for Windows (PowerShell 5.1+ or 7):
#   irm https://raw.githubusercontent.com/kuestasp/claudeline/main/install.ps1 | iex
# Downloads the latest release into %LOCALAPPDATA%\Programs\claudeline, adds it to your PATH,
# and (only if you say yes) adds the claudeline prompt + cc command to your PowerShell profile.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is much faster without the progress bar

function Step($text) { Write-Host "✻ $text" -ForegroundColor DarkYellow }

Step 'claudeline installer'
if ($env:OS -ne 'Windows_NT') { Write-Host 'This installer is for Windows. On macOS use: curl -fsSL https://raw.githubusercontent.com/kuestasp/claudeline/main/get.sh | zsh'; return }

$arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') { 'arm64' } else { 'amd64' }
$url = "https://github.com/kuestasp/claudeline/releases/latest/download/claudeline-windows-$arch.exe"
$dir = Join-Path $env:LOCALAPPDATA 'Programs\claudeline'
$exe = Join-Path $dir 'claudeline.exe'

Step "Downloading claudeline ($arch)"
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$tmp = "$exe.download"
Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing
# A running claudeline.exe can't be overwritten but can be renamed, so updates work while it's open.
if (Test-Path $exe) { Move-Item -Force $exe "$exe.old" }
Move-Item -Force $tmp $exe
Remove-Item "$exe.old" -Force -ErrorAction SilentlyContinue

Step 'Adding to PATH'
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if (-not $userPath) { $userPath = '' }
if (($userPath -split ';') -notcontains $dir) {
  [Environment]::SetEnvironmentVariable('Path', (($userPath.TrimEnd(';') + ";$dir").TrimStart(';')), 'User')
  Write-Host '  added (new terminals pick it up)'
} else {
  Write-Host '  already on PATH'
}
if (($env:Path -split ';') -notcontains $dir) { $env:Path += ";$dir" }

if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
  Write-Host '  note: Claude Code is needed only for the Claude provider. Install it with:' -ForegroundColor Yellow
  Write-Host '        irm https://claude.ai/install.ps1 | iex'
  Write-Host '        (OpenAI, Gemini, OpenRouter and your own APIs work without it)'
}

Step 'PowerShell prompt (optional)'
$hook = 'claudeline init pwsh | Out-String | Invoke-Expression'
$profilePath = $PROFILE.CurrentUserCurrentHost
$hasHook = (Test-Path $profilePath) -and ((Get-Content $profilePath -Raw) -like "*claudeline init pwsh*")
if ($hasHook) {
  Write-Host '  already installed'
} else {
  Write-Host '  Oh My Posh–style prompt with your Claude plan usage, plus a "cc" command to pick a project.'
  Write-Host '  It needs a Nerd Font in your terminal (e.g. "MesloLGS Nerd Font": https://www.nerdfonts.com).'
  $answer = Read-Host '  Add it to your PowerShell profile? [y/N]'
  if ($answer -match '^[yY]') {
    New-Item -ItemType Directory -Force -Path (Split-Path $profilePath) | Out-Null
    Add-Content -Path $profilePath -Value "`n# claudeline prompt + cc project picker`n$hook"
    # Windows PowerShell blocks profile scripts under the default "Restricted" policy.
    if ((Get-ExecutionPolicy -Scope CurrentUser) -in 'Undefined', 'Restricted' -and (Get-ExecutionPolicy) -eq 'Restricted') {
      Set-ExecutionPolicy -Scope CurrentUser RemoteSigned -Force
      Write-Host '  set execution policy for your user to RemoteSigned so the profile can load'
    }
    Write-Host '  added'
  } else {
    Write-Host '  skipped'
  }
}

Step 'Done'
Write-Host ''
Write-Host '  Open a new terminal, then:'
Write-Host '    claudeline          open the coding agent (sign in, /model, /projects, type / for commands)'
Write-Host '    claudeline status   account, plan limits, usage'
Write-Host '    claudeline update   get the newest version'
