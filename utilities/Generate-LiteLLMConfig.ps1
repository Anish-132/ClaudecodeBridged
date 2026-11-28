<#
.SYNOPSIS
    Generates core/litellm-config.yaml programmatically from the launcher's pool
    definition - single source of truth, no manual duplication.

.DESCRIPTION
    WHY: the active litellm-config.yaml (core/) had 48 model entries with each
    OpenRouter model duplicated 6x (once per key slot), hand-maintained. Every
    model addition/removal required editing 6 identical blocks. This script
    generates the config from the same model/key lists that claude-auto.ps1 uses,
    so the bridge config can never drift from the rotation pool.

    Output: core/litellm-config.yaml (the file cc-bridge.ps1 actually loads).

.PARAMETER OutputPath
    Where to write the generated YAML (default: core/litellm-config.yaml)

.EXAMPLE
    .\Generate-LiteLLMConfig.ps1
    # Regenerates core/litellm-config.yaml from current pool definition
#>

param(
    [string]$OutputPath = (Join-Path $PSScriptRoot '..\core\litellm-config.yaml')
)

# ===== POOL DEFINITION (KEEP IN SYNC with core/claude-auto.ps1) =============
# These lists mirror claude-auto.ps1's $openrouterModels, $nvidiaModels,
# $groqModels, $unoModels, $localModels, and key var arrays.

$openrouterKeyVars = @(
    "CC_OPENROUTER_KEY_1", "CC_OPENROUTER_KEY_2", "CC_OPENROUTER_KEY_3",
    "CC_OPENROUTER_KEY_4", "CC_OPENROUTER_KEY_5", "CC_OPENROUTER_KEY_6"
)

# OpenRouter models: LauncherName = what CC sends, LiteLLMModel = upstream slug.
# 2026-11-07: bare slugs need an EXPLICIT custom_llm_provider: openrouter, else
# get_llm_provider raises "LLM Provider NOT provided" and the Router drops the
# deployment (bridge served only 13/19 groups). The "openrouter/"-prefixed form
# is misrouted by the current litellm (prefix survives to the API -> 404).
# Verified: get_llm_provider(model='nvidia/x:free', custom_llm_provider='openrouter')
# -> ('nvidia/x:free', 'openrouter') — bare slug upstream, correct provider.
# 2026-11-18: crouton-alpha model died 2026-11-08 (MiniMax M3.1-Flash reveal).
# openrouter/free now uses nemotron-3-ultra-550b-a55b:free as the primary free model,
# with crouton-alpha removed from the rotation pool entirely.
$openrouterModels = @(
    # 2026-11-07: the "[1m]" suffix is a CC-side marker only (Probe-Combo strips it
    # before the API call). LiteLLM passes the model string through verbatim to
    # OpenRouter, which rejects "stealth/space-bunny-alpha[1m]" with 400
    # "not a valid model ID" (proven via bridge /v1/messages + /v1/chat/completions
    # 2026-11-07). Upstream slug must be the bare slug here.
    # 2026-11-07b: space-bunny-alpha itself is DEAD (revealed as MiniMax M3.1-Flash
    # 2026-10-19; OpenRouter 404 "no provider serves this model" via bridge). The
    # openrouter/free alias now points at the live stealth slug crouton-alpha.
    # Crouton-alpha (stealth) removed 2026-11-18: model died 2026-11-08.
    # openrouter/free now uses nemotron-3-ultra-550b-a55b:free as the opus slot.
    @{ LauncherName = "openrouter/free";                          LiteLLMModel = "nvidia/nemotron-3-ultra-550b-a55b:free" },
    @{ LauncherName = "nvidia/nemotron-3-ultra-550b-a55b:free";   LiteLLMModel = "nvidia/nemotron-3-ultra-550b-a55b:free" },
    @{ LauncherName = "nvidia/nemotron-3-super-120b-a12b:free";   LiteLLMModel = "nvidia/nemotron-3-super-120b-a12b:free" },
    @{ LauncherName = "nvidia/nemotron-3.5-lightning:free";       LiteLLMModel = "nvidia/nemotron-3.5-lightning:free" },
    @{ LauncherName = "nvidia/nemotron-3.5-super-vl:free";        LiteLLMModel = "nvidia/nemotron-3.5-super-vl:free" }
)

$nvidiaModels = @(
    # 2026-11-06: nemotron-3-super-120b-a12b 404s on NIM despite being listed in
    # /v1/models (verified native chat/completions: 404 function-not-found);
    # nemotron-3.5-super-vl-120b-a12b serves 200 on the same key. Repointed.
    @{ LauncherName = "nvidia-super";         LiteLLMModel = "nvidia_nim/nvidia/nemotron-3.5-super-vl-120b-a12b" },
    @{ LauncherName = "nvidia-nemotron";      LiteLLMModel = "nvidia_nim/nvidia/nemotron-3-ultra-550b-a55b" },
    @{ LauncherName = "nvidia-mistral-large"; LiteLLMModel = "nvidia_nim/mistralai/mistral-large-4-1t-a52b" }
)

$groqModels = @(
    @{ LauncherName = "groq-120b"; LiteLLMModel = "groq/openai/gpt-oss-120b" },
    @{ LauncherName = "groq-20b";  LiteLLMModel = "groq/openai/gpt-oss-20b" }
)

$unoModels = @(
    @{ LauncherName = "uno-qwen397";      LiteLLMModel = "openai/qwen3.5-397b-a17b:free" },
    @{ LauncherName = "uno-glm53-flash";  LiteLLMModel = "openai/glm-5.3-flash:free" },
    @{ LauncherName = "uno-glm53";        LiteLLMModel = "openai/glm-5.3:free" },
    @{ LauncherName = "uno-dsv4pro";      LiteLLMModel = "openai/deepseek-v4-pro:free" }
)

$geminiModels = @(
    @{ LauncherName = "gemini-3.6-flash"; LiteLLMModel = "gemini/gemini-3.6-flash" }
)

$localModels = @(
    @{ LauncherName = "local-chat";  LiteLLMModel = "ollama_chat/qwen2.5:7b-instruct-q4_0" }
    @{ LauncherName = "local-abl4b"; LiteLLMModel = "ollama_chat/abl4b-8k" }
)

# ===== YAML EMITTER ==========================================================

function Get-ModelBlock([string]$launcherName, [string]$litellmModel, [string]$apiBase, [string]$apiKeyVar, [string[]]$extraParams, [string]$customProvider = $null) {
    $lines = @()
    $lines += "  - model_name: $launcherName"
    $lines += "    litellm_params:"
    $lines += "      model: $litellmModel"
    if ($customProvider) { $lines += "      custom_llm_provider: $customProvider" }
    if ($apiBase)   { $lines += "      api_base: $apiBase" }
    if ($apiKeyVar) { $lines += "      api_key: os.environ/$apiKeyVar" }
    if ($extraParams) { $lines += $extraParams }
    return $lines
}

$yaml = @()
$yaml += "# AUTO-GENERATED by utilities/Generate-LiteLLMConfig.ps1 - DO NOT HAND-EDIT"
$yaml += "# Regenerate with: .\utilities\Generate-LiteLLMConfig.ps1"
$yaml += "# Source of truth: core/claude-auto.ps1 pool definition (KEEP IN SYNC)"
$yaml += ""
$yaml += "litellm_settings:"
$yaml += "  drop_params: true"
$yaml += '  additional_drop_params: ["thinking"]'
$yaml += ""
$yaml += "# All keys live in User-scope Windows env vars (set once via setx):"
$yaml += "#   CC_OPENROUTER_KEY_1..6, CC_NVIDIA_NIM_KEY, CC_GROQ_KEY,"
$yaml += "#   CC_UNOROUTER_KEY, CC_GEMINI_KEY"
$yaml += "# os.environ/<VAR> is resolved by LiteLLM at config-load time."
$yaml += ""
$yaml += "model_list:"

# --- Uno Router (free pool, via bridge) ---
$yaml += "  # ===== UNO ROUTER (free pool) ====="
foreach ($m in $unoModels) {
    $yaml += Get-ModelBlock $m.LauncherName $m.LiteLLMModel "https://api.unorouter.com/v1" "CC_UNOROUTER_KEY" $null
}

# --- Local (CPU pinned) ---
$yaml += ""
$yaml += "  # ===== LOCAL (CPU PINNED) ====="
foreach ($m in $localModels) {
    # 127.0.0.1, never localhost: .NET stalls ~2s resolving localhost on the LiteLLM port
    $extra = @("      drop_params: true", "      num_gpu: 0")
    if ($m.LauncherName -eq "local-abl4b") { $extra += "      timeout: 600" }
    $yaml += Get-ModelBlock $m.LauncherName $m.LiteLLMModel "http://127.0.0.1:11434" $null $extra
}

# --- NVIDIA NIM ---
$yaml += ""
$yaml += "  # ===== CLOUD - NVIDIA NIM ====="
foreach ($m in $nvidiaModels) {
    $yaml += Get-ModelBlock $m.LauncherName $m.LiteLLMModel "https://integrate.api.nvidia.com/v1" "CC_NVIDIA_NIM_KEY" $null
}

# --- Gemini ---
$yaml += ""
$yaml += "  # ===== CLOUD - GEMINI ====="
foreach ($m in $geminiModels) {
    $yaml += Get-ModelBlock $m.LauncherName $m.LiteLLMModel $null "CC_GEMINI_KEY" $null
}

# --- Groq ---
$yaml += ""
$yaml += "  # ===== CLOUD - GROQ ====="
foreach ($m in $groqModels) {
    $yaml += Get-ModelBlock $m.LauncherName $m.LiteLLMModel $null "CC_GROQ_KEY" $null
}

# --- OpenRouter (one block per key x model - LiteLLM load-balances across
#     same-named entries with different api_keys) ---
$yaml += ""
$yaml += "  # ===== CLOUD - OPENROUTER (load-balanced across 6 keys) ====="
for ($i = 0; $i -lt $openrouterKeyVars.Count; $i++) {
    $keyVar = $openrouterKeyVars[$i]
    $yaml += "  # --- Key slot $($i+1): $keyVar ---"
    foreach ($m in $openrouterModels) {
        # 2026-11-07: api.openrouter.ai still NXDOMAINs locally and LiteLLM cannot
        # DNS-pin, so bridge combos 1-18 were all HTTP_500. Apex openrouter.ai/api
        # serves the identical API (200 verified on /api/v1/models + /v1/messages),
        # so api_base points at the apex. 2026-11-07b: LiteLLM appends
        # /chat/completions directly to api_base, so without the /v1 suffix it
        # called https://openrouter.ai/api/chat/completions -> upstream 404
        # (proven in core/logs/litellm-boot.err.log: MaskedHTTPStatusError 404
        # for that exact URL). api_base must be the /v1 root:
        # https://openrouter.ai/api/v1.
        $yaml += Get-ModelBlock $m.LauncherName $m.LiteLLMModel "https://openrouter.ai/api/v1" $keyVar $null "openrouter"
    }
    $yaml += ""
}

# Trim trailing empty line
while ($yaml.Count -gt 0 -and $yaml[-1] -eq "") { $yaml = $yaml[0..($yaml.Count-2)] }

$yamlContent = ($yaml -join "`n") + "`n"
[System.IO.File]::WriteAllText($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath), $yamlContent, (New-Object System.Text.UTF8Encoding($false)))
$modelCount = ($yaml | Select-String "model_name:").Count
Write-Host "[OK] Generated $OutputPath : $modelCount model entries from $(($openrouterKeyVars.Count * $openrouterModels.Count) + $nvidiaModels.Count + $groqModels.Count + $unoModels.Count + $geminiModels.Count + $localModels.Count) expected" -ForegroundColor Green
