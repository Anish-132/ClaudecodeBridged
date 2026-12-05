# build-runtime.ps1 - developer tool: build the relocatable Python + LiteLLM runtime that the installer ships.
# Reproduces the PROVEN environment: Python 3.12.10 (embeddable zip) + the exact package list frozen from your working venv.
# Windows PowerShell 5.1, ASCII only. Needs internet. Takes several minutes and a few hundred MB of disk.
#   .\build-runtime.ps1
param(
  [string]$PythonVersion = '3.12.10',
  [string]$FromVenvPython = '',
  [string]$Dist = "$PSScriptRoot\dist"
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.IO.Compression.FileSystem
$enc = New-Object Text.UTF8Encoding($false)
$out = Join-Path $Dist 'python'
if (Test-Path $out) { Remove-Item $out -Recurse -Force }
New-Item -ItemType Directory $out -Force | Out-Null

function Step([string]$m) { Write-Host "== $m" -ForegroundColor Cyan }
function Native-Ok([string]$what) { if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" } }

Step 'Freeze the proven package list'
$lock = Join-Path $Dist 'requirements.lock'; $useLock = (-not $FromVenvPython) -and (Test-Path $lock); if (-not $useLock -and (-not $FromVenvPython -or -not (Test-Path $FromVenvPython))) { throw 'No dist\requirements.lock and no venv given. Pass -FromVenvPython with the path to a python.exe to freeze.' }
if ($useLock) { $lines = @(Get-Content $lock) } else { $lines = & $FromVenvPython -m pip freeze 2>$null }
if (-not $useLock) { Native-Ok 'pip freeze' }
$skip = @($lines | Where-Object { $_ -match ' @ ' -or $_ -match '^-e ' })
if ($skip.Count) { Write-Warning ("Skipping non-index packages: " + ($skip -join ', ')) }
$keep = @($lines | Where-Object { $_ -and $_ -notmatch ' @ ' -and $_ -notmatch '^-e ' })
$lock = Join-Path $Dist 'requirements.lock'
if (-not $useLock) { [IO.File]::WriteAllLines($lock, [string[]]$keep, $enc) }
"  $($keep.Count) packages pinned in $lock"

Step "Download Python $PythonVersion embeddable (64-bit)"
$zipName = "python-$PythonVersion-embed-amd64.zip"
$pyZip = Join-Path $Dist $zipName
Invoke-WebRequest -UseBasicParsing -Uri "https://www.python.org/ftp/python/$PythonVersion/$zipName" -OutFile $pyZip
$h = (Get-FileHash $pyZip -Algorithm SHA256).Hash; "  SHA256 $h"; $pinned = @{ '3.12.10' = '4ACBED6DD1C744B0376E3B1CF57CE906F9DC9E95E68824584C8099A63025A3C3' }; if ($pinned.ContainsKey($PythonVersion)) { if ($h -ne $pinned[$PythonVersion]) { Remove-Item $pyZip -Force; throw "Python zip SHA256 mismatch (got $h, expected $($pinned[$PythonVersion])). Download deleted." } else { '  hash matches the pinned value' } } else { Write-Host "  no pinned hash for $PythonVersion - compare with python.org by hand" -ForegroundColor Yellow }
[IO.Compression.ZipFile]::ExtractToDirectory($pyZip, $out)

Step 'Enable site-packages'
$mm = ($PythonVersion -split '\.')[0..1] -join ''
$pth = Join-Path $out "python$mm._pth"
$t = [IO.File]::ReadAllText($pth)
if (([regex]::Matches($t, [regex]::Escape('#import site'))).Count -ne 1) { throw "Unexpected $pth contents" }
$t = $t.Replace('#import site', "import site`r`nLib\site-packages")
[IO.File]::WriteAllText($pth, $t, $enc)

Step 'Install pip'
$gp = Join-Path $Dist 'get-pip.py'
Invoke-WebRequest -UseBasicParsing -Uri 'https://bootstrap.pypa.io/get-pip.py' -OutFile $gp
& "$out\python.exe" $gp --no-warn-script-location
Native-Ok 'get-pip'

Step 'Install the pinned packages (this is the slow part)'
& "$out\python.exe" -m pip install --no-deps --no-warn-script-location -r $lock
Native-Ok 'pip install'; & "$out\python.exe" -s -m pip check

Step 'Check the runtime'
$v = & "$out\python.exe" -s -c "import importlib.metadata as m; print(m.version('litellm'))"
Native-Ok 'import litellm'
"  litellm $v"
$ErrorActionPreference = 'Continue'; cmd /c ("`"$out\python.exe`" -s -m litellm.proxy.proxy_cli --help >nul 2>nul"); $ErrorActionPreference = 'Stop'
$cliOk = ($LASTEXITCODE -eq 0)
"  python -m litellm.proxy.proxy_cli --help : " + $(if ($cliOk) { 'works' } else { 'FAILED (cc-run needs this entry point)' })

Step 'Zip it'
$final = Join-Path $Dist "ClaudeBridged-runtime-py$PythonVersion-litellm$v.zip"
if (Test-Path $final) { Remove-Item $final -Force }
[IO.Compression.ZipFile]::CreateFromDirectory($out, $final, [IO.Compression.CompressionLevel]::Optimal, $false)
$sz = [math]::Round((Get-Item $final).Length / 1MB, 1)
"  $final  ($sz MB)"
"  SHA256 $((Get-FileHash $final -Algorithm SHA256).Hash)"
"Done. Install it with:  .\cc-install.ps1 -RuntimeZip `"$final`""
