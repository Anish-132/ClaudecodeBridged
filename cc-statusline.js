// cc-statusline.js — Claude Code status line
// Shows the ACTIVE provider/model/key by reading ~/.claude/settings.json
// (the same file claude-auto.ps1 rewrites), so it stays truthful after any
// launcher switch. Session info (cwd) comes from stdin JSON.
//
// Install (already wired in settings.json):
//   "statusLine": { "type": "command", "command": "node P:/ClaudeCode-Setup/cc-statusline.js" }

const fs = require("fs");
const path = require("path");
const os = require("os");

const C = {
  dim: (s) => `\x1b[2m${s}\x1b[0m`,
  cyan: (s) => `\x1b[36m${s}\x1b[0m`,
  yellow: (s) => `\x1b[33m${s}\x1b[0m`,
  green: (s) => `\x1b[32m${s}\x1b[0m`,
};

const k = (n) => (n >= 1000 ? `${(n / 1000).toFixed(1)}k` : String(n));

function readStdin() {
  try {
    return fs.readFileSync(0, "utf8");
  } catch {
    return "";
  }
}

function main() {
  let session = {};
  try {
    session = JSON.parse(readStdin() || "{}");
  } catch {}

  let env = {};
  try {
    const settings = JSON.parse(
      fs.readFileSync(path.join(os.homedir(), ".claude", "settings.json"), "utf8")
    );
    env = settings.env || {};
  } catch {}

  const base = env.ANTHROPIC_BASE_URL || "";
  const model = env.ANTHROPIC_MODEL || "(default)";
  // Token lives in settings.json's env block (Set-Combo writes it on every
  // switch); process env kept as fallback for launches predating that.
  const token =
    process.env.ANTHROPIC_AUTH_TOKEN || env.ANTHROPIC_AUTH_TOKEN || "";
  const keyTail = token ? `…${token.slice(-6)}` : "nokey";

  let provider = base;
  if (base.includes("openrouter")) provider = "OpenRouter";
  else if (base.includes("nvidia")) provider = "NVIDIA NIM";
  else if (base.includes("groq")) provider = "Groq";
  else if (base.includes("localhost") || base.includes("127.0.0.1")) provider = "LiteLLM";
  else if (base.includes("anthropic")) provider = "Anthropic";
  else if (base) {
    // Malformed ANTHROPIC_BASE_URL must degrade to showing the raw string,
    // never kill the whole statusline render.
    try {
      provider = new URL(base).hostname;
    } catch {}
  }

  let dir = "";
  const cwd =
    (session.workspace && session.workspace.current_dir) || session.cwd || process.cwd();
  if (cwd) dir = path.basename(cwd);

  // Session usage fields from stdin JSON (null pre-first-API-call and after
  // /compact - every segment below is conditional).
  const cw = session.context_window || {};
  const costUsd = session.cost && session.cost.total_cost_usd;

  const parts = [
    C.green(`[${provider}]`),
    C.cyan(model),
    C.dim(`key ${keyTail}`),
  ];
  if (cw.used_percentage != null)
    parts.push(C[cw.used_percentage > 80 ? "yellow" : "dim"](`${Math.round(cw.used_percentage)}% ctx`));
  if (cw.total_input_tokens || cw.total_output_tokens)
    parts.push(C.dim(`↑${k(cw.total_input_tokens)} ↓${k(cw.total_output_tokens)}`));
  if (typeof costUsd === "number" && costUsd > 0)
    parts.push(C.dim(`$${costUsd.toFixed(4)}`)); // informational on free endpoints ($0-gated)
  // >200k is NORMAL on [1m] (1M-context) models — only warn on standard-context ones
  if (session.exceeds_200k_tokens && !model.includes("[1m]")) parts.push(C.yellow("⚠ >200k"));
  if (dir) parts.push(C.dim(dir));
  process.stdout.write(parts.join(C.dim(" · ")));
}

main();
