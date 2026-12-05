# cc-keys.ps1 - manage provider keys (encrypted per user). ASCII only, PS 5.1.
#   .\cc-keys.ps1 list
#   .\cc-keys.ps1 add nvidia            (asks for the key with hidden input, tests it, then saves)
#   .\cc-keys.ps1 add openrouter key2   (optional label)
#   .\cc-keys.ps1 remove openrouter key2
#   .\cc-keys.ps1 test                  (tests every stored key against its provider)
#   .\cc-keys.ps1 import                (one-time copy from CC_* User env vars; values are never printed)
param([string]$Cmd = 'list', [string]$Provider, [string]$Label)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\keystore.ps1"
function Tail4([securestring]$s) { $p = ConvertTo-Plain $s; if ($p.Length -gt 4) { '...' + $p.Substring($p.Length - 4) } else { '...' } }
function NeedProv { if (-not $Provider -or -not $script:Providers.ContainsKey($Provider)) { throw "Say which provider you mean. Options: $($script:Providers.Keys -join ' | ')" } }

switch ($Cmd) {
  'list' {
    foreach ($pn in $script:Providers.Keys) {
      $e = @(Read-KeyStore $pn)
      "{0}: {1} key(s)" -f $script:Providers[$pn].name, $e.Count
      foreach ($k in $e) { "    {0,-8} {1}" -f $k.Label, (Tail4 $k.Secure) }
    }
  }
  'add' {
    NeedProv
    $pv = $script:Providers[$Provider]
    "Get a $($pv.name) key at: $($pv.url)"
    $sec = Read-Host 'Paste the key (hidden)' -AsSecureString
    $plain = ConvertTo-Plain $sec
    if (-not $plain.Trim()) { throw 'Nothing was pasted, so no key was saved. Try again and paste the key.' }
    if (-not $plain.StartsWith($pv.prefix)) { Write-Warning "That key does not start with '$($pv.prefix)'. Check you copied the whole key." }
    'Testing with a real request ...'
    $r = Test-ProviderKey $Provider $plain
    if ($r.Ok) { Write-Host "[ OK ] $($r.Msg)" -ForegroundColor Green } else { Write-Host "[FAIL] $($r.Msg)" -ForegroundColor Red; throw 'This key was not saved (see the reason above). Check the key and your internet connection, then try again.' }
    if (-not $Label) { $Label = 'key' + (1 + @(Read-KeyStore $Provider).Count) }
    Save-Key $Provider $Label $sec
    "Saved as '$Label' for $($pv.name)."
  }
  'remove' {
    NeedProv
    if (-not $Label) { throw 'Say which key to remove, for example key2. Run cc keys list to see the names.' }
    $n = Remove-Key $Provider $Label
    "removed $n key(s)"
  }
  'test' {
    foreach ($pn in $script:Providers.Keys) {
      foreach ($k in @(Read-KeyStore $pn)) {
        $r = Test-ProviderKey $pn (ConvertTo-Plain $k.Secure)
        "{0,-11} {1,-8} {2,-9} {3}" -f $pn, $k.Label, (Tail4 $k.Secure), $(if ($r.Ok) { 'OK: ' + $r.Msg } else { 'FAIL: ' + $r.Msg })
      }
    }
  }
  'import' {
    $c = 0
    $v = [Environment]::GetEnvironmentVariable('CC_NVIDIA_NIM_KEY')
    if ($v) { Save-Key 'nvidia' 'key1' (ConvertTo-SecureString $v -AsPlainText -Force); $c++ }
    foreach ($ev in (Get-ChildItem Env: | Where-Object { $_.Name -match '^CC_OPENROUTER_KEY_(\d+)$' })) {
      $num = [regex]::Match($ev.Name, '\d+$').Value
      Save-Key 'openrouter' "key$num" (ConvertTo-SecureString $ev.Value -AsPlainText -Force); $c++
    }
    "imported $c key(s). Originals in your env vars are untouched."
  }
  default { throw "Unknown command '$Cmd'. Use: list | add | remove | test | import" }
}
