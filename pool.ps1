# pool.ps1 - build the combo pool from models.json + key labels. ASCII only, PS 5.1.
# Usage: . .\pool.ps1; Get-Pool -ManifestPath .\models.json -Keys @{ openrouter=@('k1','k2'); nvidia=@('k1') } -IncludeExperimental
function Get-Pool {
  param(
    [Parameter(Mandatory)][string]$ManifestPath,
    [Parameter(Mandatory)][hashtable]$Keys,
    [switch]$IncludeExperimental,
    [hashtable]$KeysPerProvider = @{}
  )
  $m = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $ManifestPath).ProviderPath) | ConvertFrom-Json
  if ($m.schema -ne 1) { throw "Unsupported manifest schema: $($m.schema)" }
  $ok = @('working')
  if ($IncludeExperimental) { $ok += 'experimental' }
  $pool = @()
  foreach ($mod in ($m.models | Sort-Object priority)) {
    if ($ok -notcontains $mod.status) { continue }
    if (-not $Keys.ContainsKey($mod.provider)) { continue }
    $labels = @($Keys[$mod.provider])
    $n = 1
    if ($KeysPerProvider.ContainsKey($mod.provider)) { $n = [int]$KeysPerProvider[$mod.provider] }
    foreach ($label in ($labels | Select-Object -First $n)) {
      $pool += [pscustomobject]@{ Model=$mod.id; Provider=$mod.provider; Key=$label; Status=$mod.status; Priority=$mod.priority }
    }
  }
  $pool
}
