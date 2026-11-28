# Claude Code multi-provider routing stack (Windows)

PowerShell launcher + a local LiteLLM bridge that lets Claude Code run on several free or cheap model providers.

- `core\claude-auto.ps1` picks a provider/model combo and points Claude Code at it.
- `core\cc-bridge.ps1` runs LiteLLM on port 4000 and translates Anthropic-style requests to each provider.
- `utilities\Generate-LiteLLMConfig.ps1` generates the LiteLLM YAML (the source of truth); `litellm-config.example.yaml` shows the shape.
- `cc-doctor.ps1` is a read-only preflight check, and `core\cc-nightly.ps1` / `radar\model-radar.py` track which models are still alive.

## Setup (Windows PowerShell 5.1)

1. Create a venv named `litellm-env` in the project folder and install LiteLLM into it:
   `python -m venv litellm-env; .\litellm-env\Scripts\pip install "litellm[proxy]"`.
   Edit the paths in the scripts if you do not use `P:\ClaudeCode-Setup`.
2. Set the API keys listed in `.env.example` as User environment variables. Never commit them.
3. Generate the LiteLLM config with `utilities\Generate-LiteLLMConfig.ps1` (it writes `core\litellm-config.yaml`, overwriting any existing file).
4. Start the bridge: `core\cc-bridge.ps1` (check: `-Verify`, stop: `-Stop`).
5. Launch Claude Code through the launcher: `core\claude-auto.ps1` (health check: `-Health -Quick`).
   Optional shortcut for your PowerShell profile: `function cc { & 'P:\ClaudeCode-Setup\core\claude-auto.ps1' @args }`.

## Gotchas

- `claude-auto.ps1` keeps a UTF-8 BOM; `litellm-config.yaml` must stay BOM-less and is generated. Never `Get-Content | Set-Content` it.
- The bridge must be up before launch modes that need it.

## Security

- Keys live only in environment variables. Nothing in this repo is a credential.
- The bridge has no master key: any client that can reach port 4000 can spend your provider keys.
  It binds to `127.0.0.1` by default. To serve another machine, set `CC_BRIDGE_HOST` (for example `0.0.0.0`)
  **and** add a firewall rule limited to that machine's address.

## License

MIT, see `LICENSE`.