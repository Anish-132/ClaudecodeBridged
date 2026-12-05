# make-release.ps1 - builds the one-click release zip from this folder. Run in a normal (non-admin) window.
# Needs: dist\ClaudeBridged-runtime-*.zip (from build-runtime.ps1) and Install.cmd in this folder.
param([string]$Version = (Get-Date -Format 'yyyy.MM.dd'))
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

$rt = Get-ChildItem "$root\dist\ClaudeBridged-runtime-*.zip" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
if (-not $rt) { throw 'No runtime zip in dist. Run .\build-runtime.ps1 first.' }
if (-not (Test-Path "$root\Install.cmd")) { throw 'Install.cmd is missing from this folder.' }

$name = "ClaudeBridged-$Version"
$stage = Join-Path $root "release\$name"
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory $stage -Force | Out-Null

$include = '*.ps1', 'bridge_hooks.py', 'models.json', 'Install.cmd', 'Run-Temporary.cmd', 'README.md', 'LICENSE'
$exclude = 'cc-errprobe*', 'build-runtime.ps1', 'make-release.ps1', '*.bak*'
foreach ($pat in $include) {
  foreach ($f in Get-ChildItem $root -File -Filter $pat) {
    $skip = $false
    foreach ($x in $exclude) { if ($f.Name -like $x) { $skip = $true } }
    if (-not $skip) { Copy-Item $f.FullName $stage -Force }
  }
}
Copy-Item $rt.FullName $stage -Force

$zip = Join-Path $root "release\$name.zip"
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path "$stage\*" -DestinationPath $zip

$mb = [math]::Round((Get-Item $zip).Length / 1MB, 1)
"Built $zip ($mb MB)"
"SHA256 $((Get-FileHash $zip -Algorithm SHA256).Hash)"
"Files in the release:"
Get-ChildItem $stage | ForEach-Object { "  " + $_.Name }
