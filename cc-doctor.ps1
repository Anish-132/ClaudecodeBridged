# cc-doctor.ps1
# Read-only preflight for the Claude Code free-routing stack. Companion to
# claude-auto.ps1 - it DIAGNOSES; it never switches, launches, or writes.
#
# WHY: every check below traces to a documented incident or gotcha. None are
# speculative:
#   * TRUNCATED KEYS - the 2026-08-22 auth migration stored ~53-char copies of
#     ~73-char OpenRouter keys; the symptom was "401 User not found" on EVERY
#     slot, which looked like mass revocation until length-comparison
#     root-caused it (masterprompt v10.6). Length checking surfaces that
#     failure class in seconds instead of an evening.
#   * HAND REFILL - slots 2-6 were refilled by hand from
#     C:\Users\<YOUR_USER>\RAW_KEYS_BACKUP_DO_NOT_SHARE.txt (2026-08-23). Pasting the
#     same key into two slots is an easy slip that silently halves the pool.
#   * RETIRED KEY - tail ...1d8 is possibly revoked and DELIBERATELY unused;
#     seeing it in any slot is an error by definition.
#   * SETTINGS DRIFT - %USERPROFILE%\.claude\settings.json is regenerated
#     runtime output (claude-auto.ps1 header / CLAUDE.md gotcha #2). Hand-edits
#     or cc-local.ps1 leftovers can leave it disagreeing with
#     .claude-auto-state; this cross-checks state <-> settings <-> key slots.
#   * TIER ENDPOINTS - tier slots only resolve on the same base URL as
#     ANTHROPIC_BASE_URL (CLAUDE.md gotcha #4); a foreign model ID 404s there.
#     The tier map is validated against the ACTIVE endpoint.
#
# HYGIENE CONTRACT: prints ONLY key tails, lengths, and prefixes - never a raw
# key value (same discipline as -Pick and the statusline). Fully OFFLINE and
# write-free by default. -Probe adds exactly ONE max_tokens=1 request against
# the currently selected combo (identical wire shape to claude-auto.ps1
# -Health) to prove end-to-end auth, and ALSO appends one telemetry row
# (tails only) to .claude-auto-health.jsonl - its only disk write. Provider
# error text is scrubbed of the token/tail before it reaches output or log.
# Exit codes: 0 = no [FAIL] rows, 1 = at least one (usable from scripts).
#
# NOTE: the provider/model tables below are COPIED from claude-auto.ps1 on
# purpose - dot-sourcing it would EXECUTE it: the hard reset kills
# python/litellm processes, Set-Combo rewrites %USERPROFILE%\.claude\settings.json
# and the User-scope token, then it launches claude. KEEP IN SYNC: providers,
# models, base URLs, AND THEIR ORDER (combo indices and the state-drift rebuild
# depend on the construction order), and any new tier-map model must exist in
# $modelsByProvider here or tier checks false-FAIL as "unrecognized".

param(
    [switch]$Probe,
    [int]$TimeoutSec = 30
)

$script:fails = 0
$script:warns = 0

function Add-Ok([string]$msg)    { Write-Host "[ OK ] $msg" -ForegroundColor Green }
function Add-Warn([string]$msg)  { $script:warns++; Write-Host "[WARN] $msg" -ForegroundColor Yellow }
function Add-Fail([string]$msg)  { $script:fails++; Write-Host "[FAIL] $msg" -ForegroundColor Red }
function Add-Note([string]$msg)  { Write-Host "       $msg" -ForegroundColor DarkGray }

# ===== CONFIG TABLE (copied from claude-auto.ps1 - see KEEP IN SYNC above) ===
$openrouterKeyVars = @(
    "CC_OPENROUTER_KEY_1", "CC_OPENROUTER_KEY_2", "CC_OPENROUTER_KEY_3",
    "CC_OPENROUTER_KEY_4", "CC_OPENROUTER_KEY_5", "CC_OPENROUTER_KEY_6"
)
$otherKeyVars      = @("CC_NVIDIA_NIM_KEY", "CC_GROQ_KEY", "CC_UNOROUTER_KEY")
$allKeyVars        = @($openrouterKeyVars + $otherKeyVars)

# Models kept WITHOUT the CC-side "[1m]" context suffix here; resolution strips
# it from whatever settings.json carries before matching.
# 2026-09-22 sync with claude-auto.ps1: pool is now 27 combos (6 keys × 3 OpenRouter models
# + 2 NVIDIA + 2 Groq + 4 Uno).
# 2026-08-25 BRIDGE CONTRACT: NVIDIA/Groq/Uno combos carry the LOCAL PROXY's aliases on
# http://127.0.0.1:4000 (neither provider serves Anthropic-shaped /v1/messages).
$modelsByProvider = @{
    "OpenRouter"  = @("nvidia/nemotron-3.5-lightning:free", "nvidia/nemotron-3-ultra-550b-a55b:free", "nvidia/nemotron-3.5-super-vl:free")
    "NVIDIA"      = @("nvidia-mistral-large", "nvidia-nemotron")
    "Groq"        = @("groq-120b", "groq-20b")
    "Uno"         = @("uno-qwen397", "uno-glm53-flash", "uno-glm53", "uno-dsv4pro")
    "Local"       = @("local-abl4b")
}
$urlByProvider = @{
    "OpenRouter"  = "http://127.0.0.1:4000"
    "NVIDIA"      = "http://127.0.0.1:4000"
    "Groq"        = "http://127.0.0.1:4000"
    "Uno"         = "http://127.0.0.1:4000"
    "Local"       = "http://127.0.0.1:4000"
}
# Bridge mode detection: endpoints that route through the local LiteLLM proxy
# In bridge mode, the model's nominal provider may differ from the BASE_URL host
$bridgeEndpoints = @("http://127.0.0.1:4000", "http://localhost:4000")
$retiredTail = "1d8"

$settingsPath = "$env:USERPROFILE\.claude\settings.json"
# State file lives in core/ where claude-auto.ps1 runs (PSScriptRoot for the launcher).
# cc-doctor runs from repo root, so we must point at core's state file.
$statePath    = Join-Path $PSScriptRoot 'core\.claude-auto-state'
$script:healthLogPath = Join-Path $PSScriptRoot 'core\.claude-auto-health.jsonl'
$statuslinePath = Join-Path $PSScriptRoot "cc-statusline.js"

# Combo-pool size, matching claude-auto.ps1's construction order exactly:
# claude-auto.ps1 builds: 18 OpenRouter combos (6 keys × 3 models) + 2 NVIDIA + 2 Groq + 4 Uno + 1 Local = 27 combos.
# Uno-Guard may drop the 4 Uno combos at runtime (pool 23), so the state index can
# legitimately point past the non-Uno range; the drift check below tolerates that.
$poolCount = ($modelsByProvider["OpenRouter"].Count * 6) + $modelsByProvider["NVIDIA"].Count + $modelsByProvider["Groq"].Count + $modelsByProvider["Uno"].Count + $modelsByProvider["Local"].Count

function Get-Tail([string]$k) {
    # 6-char tail only for plausibly-real keys. A short/garbage value (already
    # FAILed on length) would otherwise print most of itself as its "tail".
    if ($k -and $k.Length -ge 30) { return $k.Substring($k.Length - 6) } else { return "??" }
}

function Resolve-Provider([string]$model) {
    if (-not $model) { return $null }
    $m = $model -replace '\[1m\]$',''
    foreach ($p in $modelsByProvider.Keys) {
        if ($modelsByProvider[$p] -contains $m) { return $p }
    }
    return $null
}

function Get-KeyVerdict([string]$varName, [string]$k) {
    # Per-prefix length bands so a healthy Groq key (~56 chars, gsk_) doesn't
    # trip the OpenRouter truncation warning (~53 vs ~73 was the incident).
    $prefix = "?"
    if     ($k.StartsWith("sk-or")) { $prefix = "sk-or";  $minLen = 64 }
    elseif ($k.StartsWith("gsk_"))  { $prefix = "gsk_";   $minLen = 50 }
    elseif ($k.StartsWith("nvapi-")){ $prefix = "nvapi-"; $minLen = 60 }
    else                            { $minLen = 0 }

    if ($k -ne $k.Trim()) {
        Add-Warn ("{0}: leading/trailing whitespace around the value (copy-paste artifact)" -f $varName)
    }
    if ($prefix -eq "?") {
        Add-Ok ("{0}: present, {1} chars, tail ...{2}  (unknown prefix - length not judged)" -f $varName, $k.Length, (Get-Tail $k))
        return
    }
    if ($k.Length -lt $minLen) {
        if ($k.Length -lt 45) {
            Add-Fail ("{0}: only {1} chars ({2}..., tail ...{3}) - far below any real {4} key" -f $varName, $k.Length, $prefix, (Get-Tail $k), $prefix)
            Add-Note  "v10.6 truncated-copy failure mode: ~53-char partial copies of ~73-char keys; presented as '401 User not found' on every request."
        } else {
            Add-Warn ("{0}: {1} chars (tail ...{2}) - under the {3}-char floor for {4} keys; suspected truncated copy" -f $varName, $k.Length, (Get-Tail $k), $minLen, $prefix)
            if ($prefix -eq "sk-or") { Add-Note "v10.6 signature: healthy sk-or keys run ~73 chars; the incident's truncated copies were ~53 and 401'd on every request." }
        }
    } else {
        Add-Ok  ("{0}: present, {1} chars, tail ...{2}" -f $varName, $k.Length, (Get-Tail $k))
    }
}

Write-Host ""
Write-Host "== CC-DOCTOR: read-only routing preflight ==" -ForegroundColor Cyan

# ===== 1. KEY SLOTS =========================================================
Write-Host "`n-- Key slots (User-scope env vars) --" -ForegroundColor Cyan
$slotValues = @{}
foreach ($var in $allKeyVars) {
    $k = [Environment]::GetEnvironmentVariable($var, 'User')
    if (-not $k) {
        Add-Fail ("{0}: NOT SET (User scope) - any combo using it will MISSING_KEY at launch" -f $var)
        continue
    }
    $slotValues[$var] = $k
    Get-KeyVerdict $var $k
    # Ends-with semantic (gotcha #9's "...1d8"), NOT Get-Tail equality -
    # Get-Tail yields 6 chars and would never equal a 3-char constant.
    if ($k.EndsWith($retiredTail)) {
        Add-Fail ("{0}: carries tail ...{1} - the possibly-revoked key that is deliberately unused" -f $var, $retiredTail)
    }
}

# Duplicate detection: same value in two slots silently halves the pool.
$dups = @($slotValues.Values | Group-Object | Where-Object { $_.Count -gt 1 })
foreach ($d in $dups) {
    $holders = @($slotValues.GetEnumerator() | Where-Object { $_.Value -eq $d.Name } | ForEach-Object { $_.Key })
    Add-Fail ("DUPLICATE KEY in {0} slots: {1} (tail ...{2})" -f $d.Count, ($holders -join ", "), (Get-Tail $d.Name))
}
if (-not $dups.Count -and $slotValues.Count) { Add-Ok ("no duplicate keys across the {0} populated slots" -f $slotValues.Count) }

# ===== 2. SETTINGS.JSON =====================================================
Write-Host "`n-- settings.json ($settingsPath) --" -ForegroundColor Cyan
$json = $null
if (-not (Test-Path $settingsPath)) {
    Add-Fail "settings.json NOT FOUND - a bare 'claude' launch would have nothing to authenticate with."
} else {
    try   { $json = Get-Content $settingsPath -Raw | ConvertFrom-Json }
    catch {
        # Exception MESSAGE deliberately not printed: PS 5.1's parse errors
        # echo an arbitrary chunk of the failing text ("Invalid JSON
        # primitive: <chunk>"), and settings.json holds the live auth token -
        # a hand-edit that broke the JSON near it would leak token fragments
        # into this output. Type name only.
        Add-Fail ("settings.json does not parse as JSON ({0}) - open it and check around any recent hand-edit" -f $_.Exception.GetType().Name)
    }

    if ($json) {
        $envBlock = $json.env
        if (-not $envBlock) {
            Add-Fail "no 'env' block - Claude Code reads its auth/model/base-url from there at startup."
        } else {
            foreach ($field in @("ANTHROPIC_BASE_URL", "ANTHROPIC_MODEL", "ANTHROPIC_AUTH_TOKEN")) {
                if (-not $envBlock.$field) { Add-Fail ("env.{0} missing/empty" -f $field) }
            }

            # Active token must byte-match a slot value. Tail-match-but-not-
            # byte-exact means whitespace crept in somewhere downstream.
            # Keyless local combo carries the 'local-no-key' placeholder by design.
            $tok = $envBlock.ANTHROPIC_AUTH_TOKEN
            if ($tok -eq 'local-no-key') {
                Add-Ok "env.ANTHROPIC_AUTH_TOKEN is the keyless-local placeholder (Local provider, no real key involved)"
            } elseif ($tok) {
                $exact = $false; $tailMatch = $false
                foreach ($v in $slotValues.Values) {
                    if ($v -eq $tok) { $exact = $true; break }
                    if ((Get-Tail $v) -eq (Get-Tail $tok)) { $tailMatch = $true }
                }
                if ($exact)    { Add-Ok ("env.ANTHROPIC_AUTH_TOKEN byte-matches slot key, tail ...{0}" -f (Get-Tail $tok)) }
                elseif ($tailMatch) { Add-Warn ("env.ANTHROPIC_AUTH_TOKEN tail ...{0} matches a slot but NOT byte-exact (whitespace/encoding drift)" -f (Get-Tail $tok)) }
                else           { Add-Fail ("env.ANTHROPIC_AUTH_TOKEN (tail ...{0}) matches NO slot key - stale settings or hand-edited; rerun Set-Combo" -f (Get-Tail $tok)) }
                if ($tok.Length -lt 45) {
                    Add-Fail ("env.ANTHROPIC_AUTH_TOKEN only {0} chars - the truncated-write variant of the v10.6 bug" -f $tok.Length)
                }
            }

            # Dual-auth conflict: SDKs send BOTH headers and the API rejects
            # the pair outright.
            if ($envBlock.PSObject.Properties["ANTHROPIC_API_KEY"] -and $envBlock.ANTHROPIC_API_KEY) {
                Add-Warn "env.ANTHROPIC_API_KEY is set alongside ANTHROPIC_AUTH_TOKEN - both get sent and auth is rejected; blank one of them"
            }

            $activeUrl = $envBlock.ANTHROPIC_BASE_URL
            $urlProvider = $null
            foreach ($p in $urlByProvider.Keys) { if ($urlByProvider[$p] -eq $activeUrl) { $urlProvider = $p } }
            if ($urlProvider) { Add-Ok ("env.ANTHROPIC_BASE_URL = {0} ({1})" -f $activeUrl, $urlProvider) }
            elseif ($activeUrl) { Add-Warn ("env.ANTHROPIC_BASE_URL '{0}' is not one of the known endpoints" -f $activeUrl) }

            # Bridge mode: when BASE_URL points at local LiteLLM proxy (127.0.0.1:4000 or localhost:4000),
            # the model's nominal provider may differ from the endpoint. Skip strict endpoint/model check.
            $isBridgeMode = $bridgeEndpoints -contains $activeUrl
            if ($isBridgeMode) {
                Add-Note ("Bridge mode detected (BASE_URL = $activeUrl) - skipping strict endpoint/model provider check")
            }

            $modelProvider = Resolve-Provider $envBlock.ANTHROPIC_MODEL
            if ($envBlock.ANTHROPIC_MODEL -and -not $modelProvider) {
                Add-Warn ("env.ANTHROPIC_MODEL '{0}' is not in any known provider table" -f $envBlock.ANTHROPIC_MODEL)
            }
            if (-not $isBridgeMode -and $urlProvider -and $modelProvider -and $urlProvider -ne $modelProvider) {
                Add-Fail ("endpoint/model MISMATCH: '{0}' lives on {1} but BASE_URL points at {2} - guaranteed 404s (gotcha #4)" -f $envBlock.ANTHROPIC_MODEL, $modelProvider, $urlProvider)
            } elseif ($urlProvider -and $modelProvider) {
                Add-Ok ("active model belongs to the active endpoint ({0})" -f $urlProvider)
            }

            # Tier map: every slot must resolve on the SAME endpoint as BASE_URL.
            # In bridge mode, skip this check since the proxy serves multiple providers.
            if (-not $isBridgeMode) {
                foreach ($tier in @("OPUS", "SONNET", "HAIKU")) {
                    $tv = $envBlock."ANTHROPIC_DEFAULT_${tier}_MODEL"
                    $tn = $envBlock."ANTHROPIC_DEFAULT_${tier}_MODEL_NAME"
                    if (-not $tv) { Add-Fail ("tier {0}: ANTHROPIC_DEFAULT_{0}_MODEL missing - /model switching breaks" -f $tier); continue }
                    if (-not $tn) { Add-Warn ("tier {0}: _NAME label missing (cosmetic, but Set-Combo always writes one)" -f $tier) }
                    $tp = Resolve-Provider $tv
                    if (-not $tp) { Add-Fail ("tier {0}: model '{1}' unrecognized - cannot verify endpoint" -f $tier, $tv); continue }
                    if ($urlProvider -and $tp -ne $urlProvider) {
                        Add-Fail ("tier {0}: '{1}' is a {2} model but the endpoint is {3} - 404 on use (gotcha #4)" -f $tier, $tv, $tp, $urlProvider)
                    } else {
                        Add-Ok ("tier {0}: {1} -> {2}{3}" -f $tier, $tv, $tp, $(if ($tn) { " ('$tn')" } else { "" }))
                    }
                }
            } else {
                Add-Note "Bridge mode: skipping tier endpoint validation (proxy serves multiple providers)"
            }

            # fallbackModel: must stay same-provider (same-endpoint rule again).
            # In bridge mode, skip this check since the proxy serves multiple providers.
            if (-not $isBridgeMode) {
                if ($json.PSObject.Properties["fallbackModel"]) {
                    $fb = @($json.fallbackModel)
                    if (-not $fb.Count) {
                        Add-Warn "fallbackModel present but empty - no 429/overload safety net on this combo"
                    } else {
                        $badFb = @()
                        foreach ($f in $fb) { if ($modelProvider -and (Resolve-Provider $f) -ne $modelProvider) { $badFb += $f } }
                        if ($badFb.Count) {
                            Add-Fail ("fallbackModel entries not on the active provider: {0}" -f ($badFb -join ", "))
                        } else {
                            Add-Ok ("fallbackModel chain intact: {0}" -f ($fb -join " -> "))
                        }
                    }
                } else {
                    Add-Warn "no fallbackModel at all - Set-Combo normally writes one every switch"
                }
            } else {
                Add-Note "Bridge mode: skipping fallbackModel provider validation (proxy serves multiple providers)"
            }
        }
    }

    # Statusline wiring (user-level settings; absence is a WARN not FAIL -
    # removing it deliberately is legitimate).
    $slCmd = $null
    if ($json.statusLine) {
        if ($json.statusLine.command) { $slCmd = $json.statusLine.command }
        elseif ($json.statusLine -is [string]) { $slCmd = $json.statusLine }
    }
    if (-not $slCmd) {
        Add-Warn "no statusLine wired in settings (expected: node P:/ClaudeCode-Setup/cc-statusline.js)"
    } elseif ($slCmd -notlike "*cc-statusline.js*") {
        Add-Warn ("statusLine wired to something unexpected: {0}" -f $slCmd)
    } else {
        Add-Ok "statusLine wired to cc-statusline.js"
    }
}
if (Test-Path $statuslinePath) { Add-Ok ("statusline script present: {0}" -f $statuslinePath) }
else { Add-Fail ("statusline script MISSING: {0}" -f $statuslinePath) }
if (Get-Command node -ErrorAction SilentlyContinue) { Add-Ok "node on PATH (statusline can render)" }
else { Add-Warn "node NOT on PATH - statusline will silently not render" }

# ===== 3. STATE FILE + DRIFT CROSS-CHECK ====================================
Write-Host "`n-- Rotation state (.claude-auto-state) --" -ForegroundColor Cyan
$stateIndex = $null
if (-not (Test-Path $statePath)) {
    Add-Warn "no state file yet - next plain launch starts at combo 1"
} else {
    try   { $stateIndex = [int](Get-Content $statePath -Raw) }
    catch {
        # No content interpolation - the file should hold one integer, but
        # echoing arbitrary unvalidated bytes into output is a bad habit.
        Add-Fail "state file does not contain a single integer"
    }
    if ($null -ne $stateIndex) {
        if ($stateIndex -lt 0 -or $stateIndex -ge $poolCount) {
            Add-Fail ("state index {0} outside 0..{1} (launcher clamps to 0, but the file is lying)" -f $stateIndex, ($poolCount - 1))
            $stateIndex = $null
        } else {
            Add-Ok ("state index {0} of {1} combos" -f $stateIndex, $poolCount)
        }
    }
}

if ($json -and $json.env -and ($null -ne $stateIndex)) {
    # Rebuild the exact combo the launcher would pick, in the same order.
    # Matches claude-auto.ps1 pool construction: 18 OpenRouter (6 keys × 3 models, keys OUTER loop)
    # + 2 NVIDIA + 2 Groq + 4 Uno + 1 Local = 27 combos. Uno-Guard may strip Uno
    # at runtime, in which case the state index maps to the Uno-less pool instead.
    $orderedCombos = @()
    foreach ($keyVar in $openrouterKeyVars) {
        foreach ($m in $modelsByProvider["OpenRouter"]) { $orderedCombos += @{ Var = $keyVar; Model = $m; Url = $urlByProvider["OpenRouter"] } }
    }
    foreach ($m in $modelsByProvider["NVIDIA"])     { $orderedCombos += @{ Var = "CC_NVIDIA_NIM_KEY"; Model = $m; Url = $urlByProvider["NVIDIA"] } }
    foreach ($m in $modelsByProvider["Groq"])       { $orderedCombos += @{ Var = "CC_GROQ_KEY";       Model = $m; Url = $urlByProvider["Groq"] } }
    foreach ($m in $modelsByProvider["Uno"])        { $orderedCombos += @{ Var = "CC_UNOROUTER_KEY";  Model = $m; Url = $urlByProvider["Uno"] } }
    foreach ($m in $modelsByProvider["Local"])      { $orderedCombos += @{ Var = "CC_LOCAL_KEYLESS";  Model = $m; Url = $urlByProvider["Local"] } }
    # Uno-Guard strips Uno combos in sensitive dirs; if the state index points into the
    # Uno range but Uno is stripped, remap against the Uno-less pool ordering.
    $unoStart = ($modelsByProvider["OpenRouter"].Count * 6) + $modelsByProvider["NVIDIA"].Count + $modelsByProvider["Groq"].Count
    $unoEnd   = $unoStart + $modelsByProvider["Uno"].Count
    if ($stateIndex -ge $unoStart -and $stateIndex -lt $unoEnd -and -not $env:CC_ALLOW_UNO) {
        $unoLess = @($orderedCombos | Where-Object { $_.Var -ne "CC_UNOROUTER_KEY" })
        if ($stateIndex -lt $unoLess.Count) { $expect = $unoLess[$stateIndex] } else { $expect = $orderedCombos[$stateIndex] }
    } else {
        $expect = $orderedCombos[$stateIndex]
    }
    $se = $json.env
    $drift = @()
    # Compare models with the CC-side "[1m]" hint stripped from BOTH sides:
    # the launcher's pool carries "nvidia/nemotron-3.5-lightning:free[1m]" verbatim into
    # settings.json, while this script's tables store bare slugs.
    $setModel = $se.ANTHROPIC_MODEL -replace '\[1m\]$',''
    if ($setModel -cne ($expect.Model -replace '\[1m\]$','')) { $drift += ("MODEL: settings='{0}' expected='{1}'" -f $se.ANTHROPIC_MODEL, $expect.Model) }
    if ($se.ANTHROPIC_BASE_URL -cne $expect.Url)  { $drift += ("BASE_URL: settings='{0}' expected='{1}'" -f $se.ANTHROPIC_BASE_URL, $expect.Url) }
    $expKey = if ($expect.Var -eq 'CC_LOCAL_KEYLESS') { 'local-no-key' } else { [Environment]::GetEnvironmentVariable($expect.Var, 'User') }
    if ($expKey -and $se.ANTHROPIC_AUTH_TOKEN -and ((Get-Tail $expKey) -cne (Get-Tail $se.ANTHROPIC_AUTH_TOKEN))) {
        $drift += ("KEY: settings tail ...{0} expected ...{1}" -f (Get-Tail $se.ANTHROPIC_AUTH_TOKEN), (Get-Tail $expKey))
    }
    if ($drift.Count) {
        Add-Fail ("STATE/SETTINGS DRIFT - state points at combo #{0} but settings disagrees:" -f ($stateIndex + 1))
        foreach ($d in $drift) { Add-Note $d }
        Add-Note "Causes: hand-edited settings, a cc-local.ps1 run, or a -Pick choice that half-applied. Rerun .\claude-auto.ps1 to resync."
    } else {
        Add-Ok ("state<->settings<->key agree (combo #{0}: {1})" -f ($stateIndex + 1), $expect.Model)
    }
}

# ===== 4. OPTIONAL LIVE PROBE ==============================================
# Row schema, path, and best-effort contract COPIED from claude-auto.ps1's
# Write-HealthLog - KEEP IN SYNC (this file deliberately shares nothing with
# the launcher; see the config-table banner at top).
function Add-HealthRow([string]$source, [int]$comboIdx, [string]$provider, [string]$model, [string]$tail, [string]$http, [int]$ms, [string]$verdict, [string]$detail) {
    # Mirrors claude-auto.ps1's Write-HealthRow discipline (KEEP IN SYNC):
    # bounded fields, surrogate-safe truncation, UTF8, best-effort single row.
    try {
        $d = "$detail"; if ($d.Length -gt 120) { $d = $d.Substring(0, 120) }
        if ($d.Length -gt 0) {
            $lc = [int][char]$d[$d.Length - 1]
            if ($lc -ge 0xD800 -and $lc -le 0xDBFF) { $d = $d.Substring(0, $d.Length - 1) }
        }
        if ("$provider".Length -gt 20) { $provider = "$provider".Substring(0, 20) }
        if ("$model".Length -gt 60)    { $model = "$model".Substring(0, 60) }
        $row = [ordered]@{
            v = 1; ts = (Get-Date).ToString("o"); src = $source; combo = $comboIdx
            provider = "$provider"; model = "$model"; keyTail = $tail; http = $http
            ms = $ms; verdict = $verdict; detail = $d
        }
        Add-Content -Path $script:healthLogPath -Value ($row | ConvertTo-Json -Compress) -Encoding UTF8 -ErrorAction Stop
    } catch {}
}

# ===== 3.5 OVERNIGHT WATCH REPORT ==========================================
# cc-nightly.ps1 leaves .claude-auto-status.json after each watch run; this
# surfaces its deltas so the morning's first doctor shows what changed while
# you slept (provider deaths, recoveries, quota shifts).
# cc-nightly.ps1 runs from core/ and writes snapshot there
$snapPath = Join-Path $PSScriptRoot 'core\.claude-auto-status.json'
if (Test-Path $snapPath) {
    Write-Host "`n-- Overnight watch --" -ForegroundColor Cyan
    try {
        $snap = Get-Content $snapPath -Raw | ConvertFrom-Json
        $ageH = ((Get-Date) - (Get-Item $snapPath).LastWriteTime).TotalHours
        if ($ageH -gt 36) {
            Add-Warn ("overnight snapshot is {0:N0}h stale - is the '{1}' task running? (.\\cc-nightly.ps1 -Status)" -f $ageH, 'CC-Nightly-Health')
        } else {
            Add-Ok ("last watch {0:N0}h ago: {1}/{2} combos alive" -f $ageH, $snap.alive, $snap.total)
        }
        if ($snap.changes -and @($snap.changes).Count) {
            foreach ($c in @($snap.changes)) {
                $cc = "Yellow"
                if ("$c" -like 'DIED*')   { $cc = "Red" }
                elseif ("$c" -like 'RECOVER*' -or "$c" -like 'BASELINE*' -or "$c" -like 'COVERED*') { $cc = "Green" }
                # UNCOVERED: coverage lost overnight (bridge proxy down, combo not
                # probed) - worth seeing, not a provider death.
                elseif ("$c" -like 'UNCOVERED*') { $cc = "DarkGray" }
                elseif ("$c" -like 'SHIFTED*' -or "$c" -like 'MISSING*') { $cc = "Yellow" }
                Write-Host ("       {0}" -f $c) -ForegroundColor $cc
            }
        } else {
            Add-Note "no provider changes recorded in the latest watch"
        }
    } catch {
        Add-Warn ("overnight snapshot unreadable ({0}) - delete it or rerun .\\cc-nightly.ps1" -f $_.Exception.GetType().Name)
    }
}

if ($Probe) {
    Write-Host "`n-- Live probe of CURRENT combo (-Probe) --" -ForegroundColor Cyan
    # Endpoint gate: never send the Bearer token to a BASE_URL outside the
    # three known providers - a tampered/mistaken URL would otherwise receive
    # the active token.
    $probeProviderOk = $false
    foreach ($p in $urlByProvider.Keys) { if ($urlByProvider[$p] -eq $json.env.ANTHROPIC_BASE_URL) { $probeProviderOk = $true } }
    if (-not $probeProviderOk) {
        Add-Warn ("probe skipped: BASE_URL '{0}' is not a known provider endpoint" -f $json.env.ANTHROPIC_BASE_URL)
    } elseif ($json -and $json.env.ANTHROPIC_BASE_URL -and $json.env.ANTHROPIC_MODEL -and $json.env.ANTHROPIC_AUTH_TOKEN) {
        # Same wire shape as claude-auto.ps1 -Health: strip the CC-side [1m]
        # hint, Bearer + anthropic-version, max_tokens=1.
        $probeModel = $json.env.ANTHROPIC_MODEL -replace '\[1m\]$',''
        $body = @{ model = $probeModel; max_tokens = 1; messages = @(@{ role = "user"; content = "ping" }) } | ConvertTo-Json -Depth 5
        $headers = @{ "Authorization" = "Bearer $($json.env.ANTHROPIC_AUTH_TOKEN)"; "anthropic-version" = "2023-06-01" }
        $verdict = "ENDPOINT_DOWN"; $http = "-"; $detail = ""
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            Invoke-WebRequest -Uri ($json.env.ANTHROPIC_BASE_URL + "/v1/messages") -Method Post -Headers $headers -ContentType "application/json" -Body $body -TimeoutSec $TimeoutSec -UseBasicParsing | Out-Null
            $sw.Stop()
            $http = "200"; $verdict = "WORKING"
        } catch {
            try {
                if ($_.Exception.Response) {
                    $http = [int]$_.Exception.Response.StatusCode
                    $verdict = switch ($http) {
                        401 { "DEAD_KEY" } 403 { "DEAD_KEY" } 402 { "QUOTA_EXHAUSTED" }
                        404 { "DEAD_MODEL" } 429 { "RATE_LIMITED(alive)" }
                        default { "HTTP_$http" }
                    }
                    # Same body-read as claude-auto.ps1 -Health: OpenRouter names
                    # the replacement slug in its "message"; route-shape deaths
                    # (NVIDIA/Groq) come back empty. The most diagnostic field.
                    try {
                        $rs = $_.Exception.Response.GetResponseStream()
                        if ($rs) { $raw = ([System.IO.StreamReader]::new($rs)).ReadToEnd(); if ($raw -match '"message"\s*:\s*"([^"]{0,160})') { $detail = $Matches[1] } }
                    } catch {}
                } elseif ($_.Exception.Message -match "timed out|timeout|aborted|canceled") { $verdict = "TIMEOUT" }
            } catch {}
            $sw.Stop()
        }
        # Feed the shared telemetry log so cc-trend sees doctor probes too.
        # Scrub token material from the provider-controlled detail text first.
        $docDetail = "$detail"
        $docToken = "$($json.env.ANTHROPIC_AUTH_TOKEN)"
        if ($docDetail -and $docToken) {
            $docDetail = $docDetail.Replace($docToken, '<redacted>')
            $docTail6 = Get-Tail $docToken
            if ($docTail6 -ne '??') { $docDetail = $docDetail.Replace($docTail6, '<redacted>') }
        }
        $docCombo = 0; if ($null -ne $stateIndex) { $docCombo = $stateIndex + 1 }
        Add-HealthRow "doctor" $docCombo "$(Resolve-Provider $probeModel)" "$($json.env.ANTHROPIC_MODEL)" (Get-Tail "$($json.env.ANTHROPIC_AUTH_TOKEN)") "$http" $sw.ElapsedMilliseconds $verdict $docDetail
        $msg = "current combo [{0}] -> HTTP {1} {2}" -f $probeModel, $http, $verdict
        if     ($verdict -eq "WORKING")              { Add-Ok $msg }
        elseif ($verdict -in @("DEAD_KEY","QUOTA_EXHAUSTED","DEAD_MODEL")) { Add-Fail ("{0} - run .\claude-auto.ps1 -Auto to move to a live combo" -f $msg) }
        elseif ($verdict -in @("TIMEOUT","ENDPOINT_DOWN")) { Add-Warn ("{0} - endpoint unreachable from here; rerun before trusting it" -f $msg) }
        else                                         { Add-Warn ("{0} - alive but throttled; -Auto will find better" -f $msg) }
        if ($detail) { Add-Note $detail }
    } else {
        Add-Warn "cannot probe: settings.json lacks base url / model / token"
    }
} else {
    Write-Host "`n(off-line mode: pass -Probe to also ping the current combo once)" -ForegroundColor DarkGray
}

# ===== SUMMARY =============================================================
Write-Host ""
if ($script:fails) {
    # Format FIRST: Write-Host has no -f operator, and a bare "-f" here would
    # bind to -ForegroundColor and choke on the integer argument.
    $summary = "== DOCTOR: {0} FAIL, {1} WARN - fix the red rows above ==" -f $script:fails, $script:warns
    Write-Host $summary -ForegroundColor Red
    exit 1
} elseif ($script:warns) {
    Write-Host ("== DOCTOR: 0 FAIL, {0} WARN - review the yellow rows above ==" -f $script:warns) -ForegroundColor Yellow
    exit 0
} else {
    Write-Host "== DOCTOR: fully clean ==" -ForegroundColor Green
    exit 0
}