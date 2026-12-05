# keystore.ps1 - per-user encrypted key store (Windows DPAPI, current user only). ASCII only, PS 5.1. Dot-source it.
# Files: %LOCALAPPDATA%\ClaudeBridged\keys\<provider>.keys   (one line per key: label<TAB>encrypted text)
$script:KeyDir = Join-Path $(if ($env:CCB_HOME) { $env:CCB_HOME } else { Join-Path $env:LOCALAPPDATA 'ClaudeBridged' }) 'keys'
$script:Providers = @{
  nvidia     = @{ name = 'NVIDIA NIM'; url = 'https://build.nvidia.com/';  prefix = 'nvapi-' }
  openrouter = @{ name = 'OpenRouter'; url = 'https://openrouter.ai/keys'; prefix = 'sk-or-' }
}
function Get-KeyFile([string]$prov) { Join-Path $script:KeyDir "$prov.keys" }
function ConvertTo-Plain([securestring]$s) {
  $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
  try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
}
function Read-KeyStore([string]$prov) {
  $out = @()
  $f = Get-KeyFile $prov
  if (-not (Test-Path $f)) { return $out }
  foreach ($line in [IO.File]::ReadAllLines($f)) {
    if (-not $line.Trim()) { continue }
    $parts = $line -split "`t", 2
    if ($parts.Count -ne 2) { continue }
    try { $sec = ConvertTo-SecureString $parts[1] } catch { continue }
    $out += [pscustomobject]@{ Label = $parts[0]; Secure = $sec }
  }
  return $out
}
function Write-KeyStore([string]$prov, $entries) {
  New-Item -ItemType Directory $script:KeyDir -Force | Out-Null
  $lines = @()
  foreach ($e in $entries) { $lines += ($e.Label + "`t" + (ConvertFrom-SecureString $e.Secure)) }
  [IO.File]::WriteAllLines((Get-KeyFile $prov), [string[]]$lines, (New-Object Text.UTF8Encoding($false)))
}
function Save-Key([string]$prov, [string]$label, [securestring]$sec) {
  $e = @(Read-KeyStore $prov | Where-Object { $_.Label -ne $label })
  $e += [pscustomobject]@{ Label = $label; Secure = $sec }
  Write-KeyStore $prov $e
}
function Remove-Key([string]$prov, [string]$label) {
  $all = @(Read-KeyStore $prov)
  $e = @($all | Where-Object { $_.Label -ne $label })
  Write-KeyStore $prov $e
  return ($all.Count - $e.Count)
}
# Put stored keys into PROCESS env vars CCB_<PROVIDER>_<n> (so the bridge can read them); returns the variable names.
function Load-StoreKeys([string]$prov) {
  $names = @(); $i = 0
  foreach ($e in (Read-KeyStore $prov)) {
    $i++
    $n = "CCB_$($prov.ToUpper())_$i"
    [Environment]::SetEnvironmentVariable($n, (ConvertTo-Plain $e.Secure), 'Process')
    $names += $n
  }
  return $names
}
function Clear-StoreKeys {
  Get-ChildItem Env: | Where-Object { $_.Name -like 'CCB_*' } | ForEach-Object { [Environment]::SetEnvironmentVariable($_.Name, $null, 'Process') }
}
# Real check against the provider. Never prints the key.
function Test-ProviderKey([string]$prov, [string]$plain) {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  try {
    if ($prov -eq 'openrouter') {
      $null = Invoke-WebRequest -UseBasicParsing -Uri 'https://openrouter.ai/api/v1/auth/key' -Headers @{ Authorization = "Bearer $plain" } -TimeoutSec 30
    } else {
      $body = '{"model":"nvidia/nemotron-3-ultra-550b-a55b","max_tokens":8,"messages":[{"role":"user","content":"hi"}]}'
      $null = Invoke-WebRequest -UseBasicParsing -Uri 'https://integrate.api.nvidia.com/v1/chat/completions' -Method Post -ContentType 'application/json' -Headers @{ Authorization = "Bearer $plain" } -Body $body -TimeoutSec 60
    }
    return [pscustomobject]@{ Ok = $true; Code = 200; Msg = 'key accepted' }
  } catch {
    $code = 0; $em = ([string]$_.Exception.Message).Split([char]10)[0]; if ($em.Length -gt 120) { $em = $em.Substring(0,120) }
    if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
    if ($code -eq 429) { return [pscustomobject]@{ Ok = $true; Code = 429; Msg = 'key looks valid but is rate-limited right now' } }
    $msg = switch ($code) { 401 { 'key rejected (401): wrong or expired key' } 403 { 'key rejected (403): no access' } 0 { "no answer ($em)" } default { "provider returned HTTP $code" } }
    return [pscustomobject]@{ Ok = $false; Code = $code; Msg = $msg }
  }
}
