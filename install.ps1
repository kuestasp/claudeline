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

Step 'Font (MesloLGS Nerd Font, for the prompt icons)'
# Per-user install, no admin needed: copy into the user font folder and register it.
$fontBase = 'https://raw.githubusercontent.com/ryanoasis/nerd-fonts/v3.5.1/patched-fonts/Meslo/S'
$fontDir = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Fonts'
$fontKey = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\Fonts'
$styles = @{ 'Regular' = 'Regular'; 'Bold' = 'Bold'; 'Italic' = 'Italic'; 'BoldItalic' = 'Bold Italic' }
$systemFont = Test-Path (Join-Path $env:WINDIR 'Fonts\MesloLGSNerdFont-Regular.ttf')
if ($systemFont -or (Test-Path (Join-Path $fontDir 'MesloLGSNerdFont-Regular.ttf'))) {
  Write-Host '  already installed'
} else {
  try {
    New-Item -ItemType Directory -Force -Path $fontDir | Out-Null
    if (-not (Test-Path $fontKey)) { New-Item -Path $fontKey -Force | Out-Null }
    foreach ($style in $styles.Keys) {
      $file = "MesloLGSNerdFont-$style.ttf"
      $target = Join-Path $fontDir $file
      Invoke-WebRequest -Uri "$fontBase/$file" -OutFile $target -UseBasicParsing
      New-ItemProperty -Path $fontKey -Name "MesloLGS Nerd Font $($styles[$style]) (TrueType)" -Value $target -PropertyType String -Force | Out-Null
    }
    # Load the font right away so already-open apps (Windows Terminal) can use it without signing out.
    try {
      Add-Type -Namespace Claudeline -Name Fonts -MemberDefinition @'
[DllImport("gdi32.dll", CharSet = CharSet.Unicode)] public static extern int AddFontResource(string file);
[DllImport("user32.dll")] public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);
'@
      foreach ($style in $styles.Keys) { [Claudeline.Fonts]::AddFontResource((Join-Path $fontDir "MesloLGSNerdFont-$style.ttf")) | Out-Null }
      $r = [IntPtr]::Zero
      [Claudeline.Fonts]::SendMessageTimeout([IntPtr]0xffff, 0x001D, [IntPtr]::Zero, [IntPtr]::Zero, 2, 1000, [ref]$r) | Out-Null
    } catch { }
    Write-Host '  installed for your user'
  } catch {
    Write-Host "  couldn't install the font ($($_.Exception.Message)). claudeline still works; set CLAUDELINE_ASCII=1 for a prompt without icons." -ForegroundColor Yellow
  }
}

# Windows Terminal: make the font the default for all profiles (a backup of settings.json is kept).
$wtSettings = @(
  (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'),
  (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json'),
  (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\settings.json')
) | Where-Object { Test-Path $_ }
foreach ($path in $wtSettings) {
  try {
    $raw = Get-Content $path -Raw
    if ($raw -match 'MesloLGS Nerd Font') { Write-Host '  Windows Terminal already uses it'; continue }
    $json = $raw | ConvertFrom-Json
    if (-not $json.profiles) { $json | Add-Member -NotePropertyName profiles -NotePropertyValue ([pscustomobject]@{}) }
    if ($json.profiles -is [array]) { throw 'old settings format' }
    if (-not $json.profiles.defaults) { $json.profiles | Add-Member -NotePropertyName defaults -NotePropertyValue ([pscustomobject]@{}) }
    $json.profiles.defaults | Add-Member -NotePropertyName font -NotePropertyValue ([pscustomobject]@{ face = 'MesloLGS Nerd Font' }) -Force
    Copy-Item $path "$path.claudeline-backup" -Force
    [IO.File]::WriteAllText($path, ($json | ConvertTo-Json -Depth 64), (New-Object Text.UTF8Encoding $false))
    Write-Host '  Windows Terminal now uses MesloLGS Nerd Font (backup: settings.json.claudeline-backup)'
  } catch {
    Write-Host '  Windows Terminal: set the font by hand — Settings → Defaults → Appearance → Font face → MesloLGS Nerd Font' -ForegroundColor Yellow
  }
}
if (-not $wtSettings) {
  Write-Host '  Tip: Windows Terminal (Microsoft Store) shows the prompt best; set its font to MesloLGS Nerd Font.'
}

Step 'PowerShell prompt (optional)'
$hook = 'claudeline init pwsh | Out-String | Invoke-Expression'
$profilePath = $PROFILE.CurrentUserCurrentHost
$hasHook = (Test-Path $profilePath) -and ((Get-Content $profilePath -Raw) -like "*claudeline init pwsh*")
if ($hasHook) {
  Write-Host '  already installed'
} else {
  Write-Host '  Oh My Posh–style prompt with your Claude plan usage, plus a "cc" command to pick a project.'
  Write-Host '  It uses the MesloLGS Nerd Font installed above (open a new terminal to see the icons).'
  $answer = if ($env:CLAUDELINE_NONINTERACTIVE -eq '1') { 'n' } else { Read-Host '  Add it to your PowerShell profile? [y/N]' }
  if ($answer -match '^[yY]') {
    New-Item -ItemType Directory -Force -Path (Split-Path $profilePath) | Out-Null
    Add-Content -Path $profilePath -Value "`n# claudeline prompt + cc project picker`n$hook"
    # Windows PowerShell blocks profile scripts under the default "Restricted" policy.
    if (((Get-ExecutionPolicy -Scope CurrentUser) -in @('Undefined', 'Restricted')) -and ((Get-ExecutionPolicy) -eq 'Restricted')) {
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
