#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""
model-radar.py — free-model catalog watchdog (standalone tool, NOT a cc-*.ps1 helper).

WHY THIS EXISTS
---------------
The whole routing stack in this folder lives and dies by free-tier model slugs that
providers silently kill or add (deepseek/*:free died mid-2026, gpt-oss-20b:free died
2026-08-23, the ox-alpha promo ended 2026-08-24). `claude-auto.ps1 -Health` finds deaths
by probing, but only AFTER a combo starts failing. This tool watches one level higher:
the public model catalogs themselves. A slug disappearing from a provider's catalog is
an early-warning signal that costs nothing to check and often fires before probes do.

Design constraints honored from CLAUDE.md:
  * Zero raw keys in any file — provider keys are read from User-scope env vars at
    runtime (CC_GROQ_KEY, CC_NVIDIA_NIM_KEY) exactly like claude-auto.ps1 does.
    OpenRouter's catalog needs no auth at all.
  * stdlib only — no pip installs, so this survives venv churn (litellm-env is disposable).
  * Telemetry hygiene mirrors .claude-auto-health.jsonl: snapshots store model IDs,
    never key material.

WHAT IT DOES
------------
  fetch   catalogs: openrouter (public) + groq + nvidia (Bearer, skipped if no key)
  diff    vs previous snapshot (model-radar-snapshot.json, atomic write)
  alarm   on TRANSITIONS of watch-list slugs: present->absent = ALARM (exit 1),
          absent->present = recovered/appeared. Absolute absence is NOT an alarm:
          first run establishes baseline, and pseudo-slugs like "openrouter/free"
          may legitimately never appear in the public catalog.
  report  human text to stdout (+ optional --out FILE), or machine JSON via --json

WATCH LIST note: pool slugs carry a CC-side "[1m]" context suffix in settings.json;
that suffix never reaches providers and is stripped here before catalog matching.

EXIT CODES (scheduled-task friendly):
  0  ok — fetched, no strict alarms (catalog changes alone are informational)
  1  >=1 watch-list slug vanished from its provider catalog since last run
  2  nothing learned — every provider failed or was skipped

USAGE (lives in radar\; run from repo root or anywhere)
-----
  python radar\model-radar.py                # fetch + diff + update snapshot
  python radar\model-radar.py --init         # write baseline snapshot only, no diff
  python radar\model-radar.py --json         # machine-readable report on stdout
  python radar\model-radar.py --out FILE     # also write the text report to FILE
  python radar\model-radar.py --no-save      # look, don't touch snapshot state
  python radar\model-radar.py --providers openrouter,groq
  python radar\model-radar.py --quiet        # print alarms/errors only
  Tests:  python radar\test_model_radar.py

Scheduled registration — REGISTERED 2026-08-25 as daily 04:27 task "CC-Model-Radar"
(Logon Mode: Interactive only — runs while you're logged in; upgrade to S4U later if
unattended-while-logged-out matters). The action points at radar-task-run.cmd because
nested quotes in schtasks /TR proved fragile from Git Bash; the wrapper also captures
stdout/stderr to model-radar-task.log for diagnosing scheduler-context failures.
Rollback:  schtasks /Delete /TN "CC-Model-Radar" /F
"""

import argparse
import http.client
import json
from concurrent.futures import ThreadPoolExecutor
import os
import random
import socket
import ssl
import sys
import tempfile
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SNAPSHOT_PATH = ROOT / "model-radar-snapshot.json"
UA = "model-radar/1.0 (personal catalog watchdog; stdlib-only)"

# Slugs the routing stack actually depends on (claude-auto.ps1 pool, catalog-level view).
# "[1m]" suffixes are CC-side only and stripped before matching.
WATCH_LIST = {
    # 2026-11-07: crouton-alpha added to the pool; space-bunny-alpha dropped
    # (revealed as MiniMax M3.1-Flash 2026-10-19, 404 "no provider serves this
    # model" via bridge 2026-11-07). Watch the live slug.
    "openrouter": ["openrouter/free", "stealth/crouton-alpha"],
    # 2026-08-26: the old entries (zai-org/glm-5.2, nvidia/nemotron-3-ultra)
    # predate gotcha #5's resolution - glm is genuinely gone from NIM's catalog
    # and nemotron-3-ultra was a TRUNCATED slug, so every run ALARMed on slugs
    # the pool no longer uses while watching nothing it does. Replaced with the
    # two upstream NIM slugs cc-bridge.ps1's aliases actually serve.
    "nvidia": ["nvidia/nemotron-3-super-120b-a12b", "nvidia/nemotron-3-ultra-550b-a55b"],
    "groq": ["openai/gpt-oss-120b", "openai/gpt-oss-20b"],
}
PROVIDERS = ("openrouter", "groq", "nvidia")


# --------------------------------------------------------------------------
# HTTP layer
# --------------------------------------------------------------------------

def scrub_secrets(text):
    """Remove any live key material from provider-controlled text before it can
    reach reports/files — mirrors the health log's scrub rule (gotcha #1)."""
    if not text:
        return text
    for var in ("CC_GROQ_KEY", "CC_NVIDIA_NIM_KEY", "CC_OPENROUTER_KEY_1",
                "ANTHROPIC_AUTH_TOKEN"):
        val = os.environ.get(var)
        if val and len(val) > 8 and val in text:
            text = text.replace(val, "[scrubbed]")
    return text


def http_json(url, headers=None, timeout=20, attempts=3, resolve=None):
    """GET url -> (parsed_json, None) or (None, error_string).

    Retries with exponential backoff + jitter on network errors, 429 and 5xx.
    Other 4xx fail immediately (retrying a 401/404 just burns time).
    Error strings are secret-scrubbed: gateways have been known to echo
    Authorization material in 401/403 bodies.
    """
    delay = 1.0
    last_err = "unknown error"
    pin = resolve or {}
    for _ in range(attempts):
        try:
            if pin:
                from urllib.parse import urlparse
                u = urlparse(url)
                host = u.hostname
                if host in pin:
                    # Connect to the pinned IP but send the real hostname as
                    # SNI + Host: HTTPSConnection derives server_hostname from
                    # the connect target, so an IP target would send SNI=IP and
                    # Cloudflare answers with a handshake failure. Wrap the
                    # socket manually with the true server_hostname instead.
                    import socket as _socket
                    raw_sock = _socket.create_connection(
                        (pin[host], u.port or 443), timeout=timeout)
                    ssock = ssl.create_default_context().wrap_socket(
                        raw_sock, server_hostname=host)
                    conn = http.client.HTTPSConnection(host, u.port or 443,
                                                       timeout=timeout)
                    conn.sock = ssock
                    path = u.path + (("?" + u.query) if u.query else "")
                    hdrs = {"User-Agent": UA, "Host": host, **(headers or {})}
                    conn.request("GET", path, headers=hdrs)
                    resp = conn.getresponse()
                    raw = resp.read().decode("utf-8", errors="replace")
                    status = resp.status
                    conn.close()
                    if status >= 400:
                        raise urllib.error.HTTPError(url, status, raw[:200], resp.headers, None)
                    try:
                        return json.loads(raw), None
                    except ValueError as e:
                        return None, scrub_secrets("invalid JSON (%s): %s" % (e, raw[:120]))
            req = urllib.request.Request(url, headers={"User-Agent": UA, **(headers or {})})
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as e:
            body = ""
            try:
                body = e.read().decode("utf-8", errors="replace")[:200]
            except Exception:
                pass
            if e.code == 429 or e.code >= 500:
                last_err = "HTTP %s: %s" % (e.code, body)
                time.sleep(delay + random.uniform(0, 0.5))
                delay *= 2
                continue
            return None, scrub_secrets("HTTP %s (no retry): %s" % (e.code, body))
        except (urllib.error.URLError, http.client.HTTPException, socket.timeout,
                TimeoutError, ConnectionError, OSError) as e:
            # http.client.HTTPException covers BadStatusLine/IncompleteRead from
            # malformed/truncated responses — neither URLError nor OSError.
            last_err = "%s: %s" % (type(e).__name__, e)
            time.sleep(delay + random.uniform(0, 0.5))
            delay *= 2
            continue
        # A provider returning an HTML error page must degrade to an error string,
        # never crash an unattended scheduled run. Bad payloads aren't retried.
        try:
            return json.loads(raw), None
        except ValueError as e:
            return None, scrub_secrets("invalid JSON (%s): %s" % (e, raw[:120]))
    return None, last_err


def fetch_openai_compat(base_url, env_var, timeout):
    """Shared fetcher for OpenAI-shaped {data:[{id,...}]} catalogs (Groq, NVIDIA NIM).

    Key comes from the named User-scope env var — indirection per house rule.
    Returns (status, payload): status in {"ok", "skip", "fail"}.
    """
    key = os.environ.get(env_var)
    if not key:
        return "skip", "%s not set in environment" % env_var
    data, err = http_json(base_url, headers={"Authorization": "Bearer " + key}, timeout=timeout)
    if err:
        return "fail", err
    items = data.get("data") if isinstance(data, dict) else None
    if not isinstance(items, list):
        return "fail", "unexpected response shape (no data[] array)"
    ids = sorted(str(m.get("id")) for m in items if isinstance(m, dict) and m.get("id"))
    return "ok", ids


def fetch_openrouter(timeout):
    """OpenRouter public catalog — no auth. Returns (status, payload).

    payload = {"ids": all model ids, "free": ids whose pricing is 0/0}.
    Free detection: OpenRouter exposes pricing as strings; genuinely-free models
    carry prompt=="0" and completion=="0". Anything else (incl. missing pricing)
    counts as non-free — false negatives are safer than false positives here.
    The API pages at a default limit (500 today); total_count reveals silent
    truncation, which is surfaced rather than swallowed.
    """
    # 2026-11-06: api.openrouter.ai's DNS record vanished overnight (NXDOMAIN on
    # every resolver incl. public DoH). Apex Cloudflare IPs still serve the api
    # vhost (verified: /api/v1/models and /api/v1/messages both 200 with
    # Host/SNI api.openrouter.ai via --resolve 104.18.2.115), so pin the IP.
    # If the record comes back, drop the resolve= pin.
    data, err = http_json(
        "https://api.openrouter.ai/api/v1/models", timeout=timeout,
        resolve={"api.openrouter.ai": "104.18.2.115"})
    if err:
        return "fail", err
    items = data.get("data") if isinstance(data, dict) else None
    if not isinstance(items, list):
        return "fail", "unexpected response shape (no data[] array)"
    ids, free_ids = [], []
    for m in items:
        if not isinstance(m, dict):
            # OpenRouter is unauthenticated — never trust element shapes; a
            # string/null in data[] must degrade to "skipped entry", not crash.
            continue
        mid = m.get("id")
        if not mid:
            continue
        ids.append(str(mid))
        pricing = m.get("pricing") or {}
        if str(pricing.get("prompt")) == "0" and str(pricing.get("completion")) == "0":
            free_ids.append(str(mid))
    total = data.get("total_count")
    truncated = isinstance(total, int) and total > len(ids)
    return "ok", {"ids": sorted(ids), "free": sorted(free_ids),
                  "truncated": total if truncated else None}


def fetch_provider(name, timeout):
    if name == "openrouter":
        return fetch_openrouter(timeout)
    if name == "groq":
        return fetch_openai_compat(
            "https://api.groq.com/openai/v1/models", "CC_GROQ_KEY", timeout)
    if name == "nvidia":
        return fetch_openai_compat(
            "https://integrate.api.nvidia.com/v1/models", "CC_NVIDIA_NIM_KEY", timeout)
    return "fail", "unknown provider: %s" % name


# --------------------------------------------------------------------------
# Pure diff logic (kept function-pure for unittest without network)
# --------------------------------------------------------------------------

def normalize_slug(slug):
    """Strip CC-side context suffixes like '[1m]' before catalog matching."""
    return slug[:-4] if slug.endswith("[1m]") else slug


def diff_ids(old_ids, new_ids):
    """(added, removed) as sorted lists."""
    old_s, new_s = set(old_ids or []), set(new_ids or [])
    return sorted(new_s - old_s), sorted(old_s - new_s)


def diff_watch(old_watch, new_watch, watch_list, checked=None):
    """Transition-based watch results.

    Returns list of dicts: {provider, slug, verdict} where verdict in:
      BASELINE        first observation, no prior state
      still-present   present now, present before -> boring, good
      ALARM-vanished  present before, absent now  -> exit-code signal
      RECOVERED       absent before, present now   -> good news worth surfacing
      not-checked     provider not fetched this run — never judge transitions
                      on stale data (prevents false alarms on --providers subsets)

    `checked` = set of providers whose catalogs were successfully fetched now.
    """
    out = []
    for provider, slugs in watch_list.items():
        was_checked = checked is None or provider in checked
        for raw in slugs:
            slug = normalize_slug(raw)
            key = "%s/%s" % (provider, slug)
            if not was_checked:
                out.append({"provider": provider, "slug": slug, "verdict": "not-checked"})
                continue
            now = bool(new_watch.get(key))
            before = old_watch.get(key) if isinstance(old_watch, dict) else None
            if before is None:
                verdict = "BASELINE" if now else "BASELINE-absent"
            elif now and before:
                verdict = "still-present"
            elif now and not before:
                verdict = "RECOVERED"
            elif not now and before:
                verdict = "ALARM-vanished"
            else:
                verdict = "still-absent"
            out.append({"provider": provider, "slug": slug, "verdict": verdict})
    return sorted(out, key=lambda r: (r["provider"], r["slug"]))


def build_report(now_ts, results, old_snap, watch_list):
    """Assemble the full report dict (text rendering happens separately).

    `results` = {provider: {"status": ok|skip|fail, "payload"| "error"}}
    """
    old_providers = (old_snap or {}).get("providers", {})
    old_watch = (old_snap or {}).get("watch", {})
    new_watch = {}
    lines = []
    alarms = []
    ok_count = 0

    for provider in PROVIDERS:
        res = results.get(provider, {"status": "skip", "error": "not requested"})
        status = res["status"]
        if status != "ok":
            label = {"skip": "skip", "fail": "FAIL"}[status]
            lines.append("[%s] %-11s: %s" % (label, provider, res.get("error", "")))
            continue
        ok_count += 1
        payload = res["payload"]
        ids = payload["ids"] if isinstance(payload, dict) else payload
        extra = ""
        free_set = set()
        if isinstance(payload, dict):
            free_set = set(payload["free"])
            extra = " (%d free)" % len(free_set)
            if payload.get("truncated"):
                lines.append("[warn] %-9s: catalog TRUNCATED by API page limit — saw %d of %s"
                             " (diffs below are incomplete; raise --timeout or follow pagination)"
                             % (provider, len(ids), payload["truncated"]))
            new_watch.update({"%s/%s" % (provider, normalize_slug(s)): (normalize_slug(s) in set(payload["ids"]) or s in set(payload["ids"]))
                              for s in watch_list.get(provider, [])})
        else:
            new_watch.update({"%s/%s" % (provider, normalize_slug(s)): (normalize_slug(s) in set(ids) or s in set(ids))
                              for s in watch_list.get(provider, [])})
        prev = old_providers.get(provider, {})
        added, removed = diff_ids(prev.get("ids"), ids)
        tag = "baseline" if not prev.get("ids") else "+%d / -%d since last" % (len(added), len(removed))
        lines.append("[ok] %-11s: %d models%s  %s" % (provider, len(ids), extra, tag))
        # free-model changes are the signal; mark them so paid churn doesn't bury it
        for mid in added[:15]:
            lines.append("     + %s%s" % (mid, " [free]" if mid in free_set else ""))
        for mid in removed[:15]:
            lines.append("     - %s%s" % (mid, " [free]" if mid in free_set else ""))
        # dedicated free-set churn view (informational only — never drives exit codes);
        # skipped on baseline runs so the first comparison doesn't dump the whole set
        if isinstance(payload, dict) and prev.get("ids"):
            f_added, f_removed = diff_ids(prev.get("free") or [], payload["free"])
            if f_added or f_removed:
                lines.append("     ~ free-tier churn: +%d / -%d" % (len(f_added), len(f_removed)))
                for mid in f_added[:8]:
                    lines.append("     [FREE+] %s" % mid)
                for mid in f_removed[:8]:
                    lines.append("     [FREE-] %s" % mid)
        if len(added) > 15:
            lines.append("     ... +%d more" % (len(added) - 15))
        if len(removed) > 15:
            lines.append("     ... -%d more" % (len(removed) - 15))

    watch_rows = diff_watch(old_watch, new_watch, watch_list,
                            checked={p for p, r in results.items() if r["status"] == "ok"})
    lines.append("")
    lines.append("WATCH LIST (transition-based; baseline run records, later runs compare)")
    for row in watch_rows:
        marker = {"ALARM-vanished": "!!", "RECOVERED": "++", "BASELINE": " *",
                  "BASELINE-absent": " -", "still-present": "  ", "still-absent": "  ",
                  "not-checked": " ?"}[row["verdict"]]
        lines.append("  %s %-11s %-28s %s" % (marker, row["provider"], row["slug"], row["verdict"]))
        if row["verdict"] == "ALARM-vanished":
            alarms.append("%s/%s vanished from public catalog" % (row["provider"], row["slug"]))

    exit_code = 0
    if ok_count == 0:
        exit_code = 2
    elif alarms:
        exit_code = 1

    return {
        "ts": now_ts,
        "lines": lines,
        "watch": new_watch,
        "watch_rows": watch_rows,
        "alarms": alarms,
        "exit_code": exit_code,
    }


def render_text(report, quiet=False):
    """Full human report, or (--quiet) just failures/alarms — never diffs or tables."""
    if quiet:
        out = ["MODEL RADAR (quiet) — %s" % report["ts"]]
        out += [l for l in report["lines"] if l.startswith("[FAIL]") or l.startswith("[skip]")]
        for a in report["alarms"]:
            out.append("ALARM: %s" % a)
        if not report["alarms"]:
            out.append("no alarms (providers failing/skipped above, if any)")
        out.append("exit code: %d" % report["exit_code"])
        return "\n".join(out)
    head = [
        "MODEL RADAR — %s" % report["ts"],
        "=" * 64,
    ]
    body = list(report["lines"])
    tail = []
    if report["alarms"]:
        tail.append("")
        for a in report["alarms"]:
            tail.append("ALARM: %s" % a)
        tail.append("(cross-check with: .\\claude-auto.ps1 -Health)")
    tail.append("")
    tail.append("exit code: %d" % report["exit_code"])
    return "\n".join(head + body + tail)


# --------------------------------------------------------------------------
# Snapshot I/O (atomic — crash mid-write must never corrupt state)
# --------------------------------------------------------------------------

def load_snapshot(path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    except (ValueError, OSError) as e:
        print("[warn] snapshot unreadable (%s) — starting fresh baseline" % e, file=sys.stderr)
        return None


def save_snapshot(path, snap):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(path.parent), prefix=path.name, suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(snap, f, ensure_ascii=True, indent=1)
        # os.replace is atomic but can hit transient PermissionError on Windows
        # (AV/indexer holding the target briefly) — retry rather than corrupt/crash.
        for attempt in range(3):
            try:
                os.replace(tmp_name, str(path))
                break
            except PermissionError:
                if attempt == 2:
                    raise
                time.sleep(0.1 * (attempt + 1))
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="model-radar",
        description="Watch free-model catalogs (OpenRouter/Groq/NVIDIA) for additions, "
                    "removals, and watch-list vanishings. Stdlib-only; keys come from env vars.",
        epilog="Exit codes: 0 = ok/no alarms, 1 = watch-list slug vanished from its "
               "provider catalog (cross-check .\\claude-auto.ps1 -Health), "
               "2 = nothing learned (all providers failed/skipped).")
    parser.add_argument("--init", action="store_true",
                        help="write a fresh baseline snapshot without diffing")
    parser.add_argument("--json", dest="as_json", action="store_true",
                        help="machine-readable report on stdout instead of text")
    parser.add_argument("--out", metavar="FILE", help="also write the text report to FILE")
    parser.add_argument("--no-save", action="store_true", help="do not update the snapshot")
    parser.add_argument("--quiet", action="store_true", help="suppress informational output")
    parser.add_argument("--timeout", type=int, default=20, help="per-request timeout seconds")
    parser.add_argument("--providers", default=",".join(PROVIDERS),
                        help="comma list from: %s" % ", ".join(PROVIDERS))
    args = parser.parse_args(argv)

    # Windows consoles default to cp1252; force utf-8-safe output, ASCII-only content anyway.
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

    wanted = [p.strip().lower() for p in args.providers.split(",") if p.strip()]
    bad = [p for p in wanted if p not in PROVIDERS]
    if bad:
        parser.error("unknown provider(s): %s" % ", ".join(bad))

    now_ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    results = {}
    # Fetch providers concurrently: three serial round-trips become one
    # wall-clock window (worst-case sweep time = slowest provider, not their sum).
    def _probe(name):
        status, payload = fetch_provider(name, args.timeout)
        return name, {"status": status, **({"payload": payload} if status == "ok"
                                           else {"error": payload})}

    with ThreadPoolExecutor(max_workers=max(1, len(wanted))) as ex:
        for name, res in ex.map(_probe, [n for n in PROVIDERS if n in wanted]):
            results[name] = res

    # Watch presence must be computed even when only some providers were requested,
    # but transitions are only meaningful against a full-provider snapshot; partial
    # runs keep their slice updated and leave other slices untouched below.
    old_snap = load_snapshot(SNAPSHOT_PATH)

    if args.init:
        snap = {"version": 1, "ts": now_ts, "providers": {}, "watch": {}}
        for name, res in results.items():
            if res["status"] == "ok":
                payload = res["payload"]
                snap["providers"][name] = {
                    "ts": now_ts,
                    "ids": payload["ids"] if isinstance(payload, dict) else payload,
                }
                if isinstance(payload, dict):
                    snap["providers"][name]["free"] = payload["free"]
        # seed watch map from whatever succeeded
        rep = build_report(now_ts, results, None, WATCH_LIST)
        snap["watch"] = rep["watch"]
        if not args.no_save:
            try:
                save_snapshot(SNAPSHOT_PATH, snap)
            except OSError as e:
                # State staleness is not an alarm — never let a locked snapshot
                # file turn into exit code 1 (or a traceback) on an unattended run.
                print("[warn] could not save snapshot: %s" % e, file=sys.stderr)
        text = render_text(rep)
        if not args.quiet:
            print(text)
        _write_out(args, text)
        return 0

    report = build_report(now_ts, results, old_snap, WATCH_LIST)

    # Merge new watch slice over old so partial --providers runs don't erase others.
    merged_watch = dict((old_snap or {}).get("watch", {}))
    merged_watch.update({k: v for k, v in report["watch"].items()})

    if not args.no_save and any(r["status"] == "ok" for r in results.values()):
        snap = {"version": 1, "ts": now_ts, "providers": {}, "watch": merged_watch}
        for name, res in results.items():
            if res["status"] == "ok":
                payload = res["payload"]
                snap["providers"][name] = {
                    "ts": now_ts,
                    "ids": payload["ids"] if isinstance(payload, dict) else payload,
                }
                if isinstance(payload, dict):
                    snap["providers"][name]["free"] = payload["free"]
        # preserve last-seen data for providers not requested this run
        for name, prev in ((old_snap or {}).get("providers", {})).items():
            if name not in snap["providers"]:
                snap["providers"][name] = prev
        try:
            save_snapshot(SNAPSHOT_PATH, snap)
        except OSError as e:
            print("[warn] could not save snapshot: %s" % e, file=sys.stderr)

    if args.as_json:
        print(json.dumps({
            "ts": report["ts"],
            "alarms": report["alarms"],
            "watch": report["watch_rows"],
            "exit_code": report["exit_code"],
        }, indent=2))
    elif args.quiet:
        # quiet contract: failures + alarms only, never the full report
        print(render_text(report, quiet=True))
    else:
        print(render_text(report))

    # A bad --out path must never crash an unattended run after state was saved.
    try:
        _write_out(args, render_text(report))
    except OSError as e:
        print("[warn] could not write --out file: %s" % e, file=sys.stderr)
    return report["exit_code"]


def _write_out(args, text):
    if not args.out:
        return
    out_path = Path(args.out)
    # Task Scheduler resolves relative paths against System32 — create parents
    # so a relative --out still lands where the operator asked.
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(text, encoding="utf-8")


if __name__ == "__main__":
    sys.exit(main())
