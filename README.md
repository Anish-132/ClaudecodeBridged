# ClaudeBridged

Run Claude Code on free models from NVIDIA NIM and OpenRouter, on Windows.

> **Unofficial community project.** Not made by or endorsed by Anthropic, and Anthropic does not support running Claude Code on other models. It may break when Claude Code updates. Free models are weaker than Claude and have rate limits.

## One-command install

In Windows PowerShell:

```powershell
irm https://raw.githubusercontent.com/Anish-132/ClaudecodeBridged/main/bootstrap.ps1 | iex
```

It asks whether you want **Install** (permanent, for your Windows user, no admin rights) or **Temporary** (nothing installed; everything runs from a `ClaudeBridged-Temporary` folder on your Desktop, and deleting that folder removes it all, including its keys). To skip the question, choose first:

```powershell
$env:CCB_MODE = 'temporary'   # or 'install'
irm https://raw.githubusercontent.com/Anish-132/ClaudecodeBridged/main/bootstrap.ps1 | iex
```

The script finds the newest release, downloads the zip (about 190 MB, so the first download can take a while on a slow connection; it retries and resumes), checks its SHA256 against the one GitHub recorded for the release, and starts the mode you chose.

The hash check catches a damaged download. It does not protect against a compromised repository, because the hash comes from the same release as the zip. Read [bootstrap.ps1](bootstrap.ps1) before piping any script to `iex`, this one included.

Prefer to do it by hand? Use the release zip as below.
## Two ways to use it

Download the release zip and unzip it somewhere permanent (not `%TEMP%`, Windows clears it).

| | What to do | What it changes |
|---|---|---|
| **Install** | Double-click `Install.cmd` | Installs for your Windows user under `%LOCALAPPDATA%\ClaudeBridged` and adds one folder to your user PATH. No admin rights. Then opens the first-run screen. |
| **Temporary** | Double-click `Run-Temporary.cmd` | Nothing outside its folder. Unpacks into a `portable` folder next to it, with its own key store. Delete the folder to remove everything. |

Both need your own free API key: NVIDIA NIM or OpenRouter. The first-run screen (`cc setup`) asks for it with hidden input and tests it before saving.

## Requirements

- Windows 10 1809 or newer, Windows PowerShell 5.1
- Claude Code installed (follow Anthropic's official setup instructions)
- At least one free API key

## How it works

`cc` starts a small local bridge (LiteLLM) on `127.0.0.1:4100`, points Claude Code at it for that one session with environment variables, and stops the bridge when you exit. It does not edit your `~/.claude/settings.json` or your PowerShell profile.

## Commands (after Install)

| Command | What it does |
|---|---|
| `cc` | Start Claude Code on the last used model |
| `cc pick` | Choose a model from the list |
| `cc next` | Switch to the next model and start |
| `cc list` | Show the models and which key variables were found (names only) |
| `cc keys list\|add\|remove\|test\|import` | Manage provider keys |
| `cc setup` | First-run screen: paste a key, get a green tick |
| `cc health` / `cc selftest` | Real test of every model (say hi + read a file) |
| `cc doctor` | Check Windows, PowerShell, Claude Code, keys, bridge port, runtime |
| `cc bridge stop` | Stop a bridge left over after a crash |
| `cc uninstall` | Remove ClaudeBridged (asks whether to keep your saved keys) |

Options for start, pick, next and list: `-Keys N` (use up to N keys per provider) and `-Experimental`.

If PowerShell finds another command called `cc` first (for example a function in your profile), use `cc.cmd`.

## Keys and security

- Keys are encrypted per Windows user (DPAPI). They are typed with hidden input and never printed, only the last 4 characters.
- A key that fails a real provider test is not saved.
- The bridge listens on `127.0.0.1` only and uses a random token per session. It has no other authentication, so do not expose its port to your network.
- Temporary mode keeps its keys inside its own `portable` folder.

## Models

The list lives in `models.json`. A model is included only after it passed `cc selftest`: a normal reply plus a file read through Claude Code's tools.

## Known limitations

- The first reply after a pause can take about 15 seconds.
- Groq is not supported. Its free tier allows only 8,000 tokens per minute, too small for Claude Code requests, and the replies come back blank.
- `cc doctor` and `cc health` send small requests, so a model can look alive and still fail in a long session. The selftest is the real check.
- Free-tier quotas are often per account, not per key, so extra keys may not add capacity.

## Troubleshooting

- `cc doctor` shows what is missing.
- Port 4100 busy: `cc bridge stop`, then try again.
- The last 6 session logs are kept in `%LOCALAPPDATA%\ClaudeBridged\data` as `run-bridge-<date>.log` and `.err.log`.
- Set `CCB_DEBUG=1` to see full PowerShell errors instead of one-line messages.

## License

MIT, see `LICENSE`.
