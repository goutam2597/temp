<#
  Builds the TeamPulse agent for a given server and packages it as an installer.

    powershell -ExecutionPolicy Bypass -File installer\build_installer.ps1
    powershell -ExecutionPolicy Bypass -File installer\build_installer.ps1 -Server https://teampulse.kreativdev.com -SkipBuild

  Needs Flutter and Inno Setup 6 (winget install JRSoftware.InnoSetup).
  Output: dist\TeamPulse-<version>-windows-setup.exe
#>
param(
  [string]$Server = 'https://teampulse.kreativdev.com',
  [switch]$SkipBuild
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Set-Location $root

$version = ((Select-String -Path pubspec.yaml -Pattern '^version:\s*([0-9.]+)').Matches[0].Groups[1].Value)

if (-not $SkipBuild) {
  flutter build windows --release "--dart-define=TEAMPULSE_SERVER=$Server"
  if ($LASTEXITCODE -ne 0) { throw 'flutter build failed' }
}

# App-local VC++ runtime (the same DLLs the original installer shipped).
$vc = Join-Path $PSScriptRoot 'vcruntime'
New-Item -ItemType Directory -Force $vc | Out-Null
foreach ($d in 'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll') {
  $src = Join-Path $env:WINDIR "System32\$d"
  if (Test-Path $src) { Copy-Item $src $vc -Force }
}

$iscc = @(
  "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe",
  "$env:ProgramFiles\Inno Setup 6\ISCC.exe",
  "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $iscc) { throw 'Inno Setup 6 not found. Install it with: winget install JRSoftware.InnoSetup' }

& $iscc "/DAppVersion=$version" (Join-Path $PSScriptRoot 'teampulse.iss')
if ($LASTEXITCODE -ne 0) { throw 'ISCC failed' }
Get-Item (Join-Path $root "dist\TeamPulse-$version-windows-setup.exe")
