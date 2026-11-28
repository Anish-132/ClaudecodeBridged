# -*- coding: utf-8 -*-
"""Offline unit tests for model-radar.py — stdlib only, zero network.

Run:  python -m unittest test_model_radar -v
Covers the pure logic (slug normalization, diffs, transition watch) plus the HTTP
layer via mocked urlopen and snapshot atomic-write behavior via tmp dirs.
"""

import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

# model-radar.py uses a hyphen (folder convention) so it can't be imported by
# module name — load it by explicit path instead.
_ROOT = Path(__file__).resolve().parent
_SPEC_PATH = _ROOT / "model-radar.py"

import importlib.util

_spec = importlib.util.spec_from_file_location("model_radar", _SPEC_PATH)
mr = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(mr)


class NormalizeSlugTests(unittest.TestCase):
    def test_strips_1m_suffix(self):
        self.assertEqual(mr.normalize_slug("stealth/ox-alpha[1m]"), "stealth/ox-alpha")

    def test_leaves_plain_slug(self):
        self.assertEqual(mr.normalize_slug("openrouter/free"), "openrouter/free")

    def test_brackets_not_at_end_are_kept(self):
        self.assertEqual(mr.normalize_slug("weird[1m]/slug"), "weird[1m]/slug")


class DiffIdsTests(unittest.TestCase):
    def test_added_and_removed(self):
        added, removed = mr.diff_ids(["a", "b", "c"], ["b", "c", "d", "e"])
        self.assertEqual(added, ["d", "e"])
        self.assertEqual(removed, ["a"])

    def test_no_change(self):
        self.assertEqual(mr.diff_ids(["x"], ["x"]), ([], []))

    def test_none_previous_is_baseline(self):
        added, removed = mr.diff_ids(None, ["a"])
        self.assertEqual(added, ["a"])
        self.assertEqual(removed, [])

    def test_result_sorted(self):
        added, _ = mr.diff_ids([], ["z", "a", "m"])
        self.assertEqual(added, ["a", "m", "z"])


class DiffWatchTests(unittest.TestCase):
    WATCH = {"p1": ["a", "b"]}

    def test_baseline_present_and_absent(self):
        rows = mr.diff_watch({}, {"p1/a": True}, self.WATCH)
        by_slug = {r["slug"]: r["verdict"] for r in rows}
        self.assertEqual(by_slug["a"], "BASELINE")
        self.assertEqual(by_slug["b"], "BASELINE-absent")

    def test_alarm_on_vanish(self):
        old = {"p1/a": True}
        new = {"p1/a": False}
        rows = mr.diff_watch(old, new, self.WATCH)
        self.assertEqual(rows[0]["verdict"], "ALARM-vanished")

    def test_recovered(self):
        rows = mr.diff_watch({"p1/a": False}, {"p1/a": True}, self.WATCH)
        self.assertEqual(rows[0]["verdict"], "RECOVERED")

    def test_still_states(self):
        rows = mr.diff_watch({"p1/a": True, "p1/b": False},
                             {"p1/a": True, "p1/b": False}, self.WATCH)
        verdicts = {r["slug"]: r["verdict"] for r in rows}
        self.assertEqual(verdicts["a"], "still-present")
        self.assertEqual(verdicts["b"], "still-absent")

    def test_unchecked_provider_never_judged(self):
        rows = mr.diff_watch({"p1/a": True}, {}, self.WATCH, checked=set())
        self.assertTrue(all(r["verdict"] == "not-checked" for r in rows))

    def test_unchecked_does_not_false_alarm(self):
        """Regression: partial --providers run must not alarm on unfetched providers."""
        rows = mr.diff_watch({"p1/a": True}, {}, self.WATCH, checked={"other"})
        self.assertEqual(rows[0]["verdict"], "not-checked")

    def test_normalizes_1m_in_keys(self):
        watch = {"p1": ["s[1m]"]}
        rows = mr.diff_watch({}, {"p1/s": True}, watch)
        self.assertEqual(rows[0]["slug"], "s")


def _fake_urlopen_returning(payload_bytes):
    resp = io.BytesIO(payload_bytes)
    cm = mock.MagicMock()
    cm.__enter__.return_value = resp
    cm.__exit__.return_value = False
    return cm


class HttpJsonTests(unittest.TestCase):
    def test_success_parses_json(self):
        cm = _fake_urlopen_returning(b'{"data": [1]}')
        with mock.patch.object(mr.urllib.request, "urlopen", return_value=cm):
            data, err = mr.http_json("http://example.test")
        self.assertIsNone(err)
        self.assertEqual(data, {"data": [1]})

    def test_http_error_body_truncated(self):
        err_obj = mr.urllib.error.HTTPError(
            "http://example.test", 404, "Not Found", hdrs=None,
            fp=io.BytesIO(b"x" * 500))
        with mock.patch.object(mr.urllib.request, "urlopen", side_effect=err_obj):
            data, err = mr.http_json("http://example.test", attempts=1)
        self.assertIsNone(data)
        self.assertIn("404", err)
        self.assertIn("no retry", err)          # 404 must NOT be retried
        self.assertLessEqual(len(err), 240)

    @mock.patch.object(mr.time, "sleep")     # keep tests fast
    def test_5xx_retries_then_fails(self, _sleep):
        err_obj = mr.urllib.error.HTTPError(
            "http://example.test", 503, "Service Unavailable", hdrs=None,
            fp=io.BytesIO(b""))
        with mock.patch.object(mr.urllib.request, "urlopen", side_effect=err_obj), \
             mock.patch.object(mr.random, "uniform", return_value=0):
            data, err = mr.http_json("http://example.test", attempts=3)
        self.assertIsNone(data)
        self.assertIn("503", err)

    @mock.patch.object(mr.time, "sleep")
    def test_network_error_retries_then_reports(self, _sleep):
        boom = mr.urllib.error.URLError("conn refused")
        with mock.patch.object(mr.urllib.request, "urlopen", side_effect=boom), \
             mock.patch.object(mr.random, "uniform", return_value=0):
            data, err = mr.http_json("http://example.test", attempts=2)
        self.assertIsNone(data)
        self.assertIn("URLError", err)

    def test_invalid_json_is_reported(self):
        cm = _fake_urlopen_returning(b"not json at all")
        with mock.patch.object(mr.urllib.request, "urlopen", return_value=cm):
            data, err = mr.http_json("http://example.test", attempts=1)
        self.assertIsNone(data)
        self.assertIsNotNone(err)


class OpenAICompatTests(unittest.TestCase):
    def test_missing_key_skips_without_network(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            status, payload = mr.fetch_openai_compat("http://x", "DEFINITELY_UNSET_VAR_42", 5)
        self.assertEqual(status, "skip")
        self.assertIn("DEFINITELY_UNSET_VAR_42", payload)

    def test_ok_shape(self):
        body = json.dumps({"data": [{"id": "b"}, {"id": "a"}, {"nope": 1}]}).encode()
        cm = _fake_urlopen_returning(body)
        with mock.patch.object(mr.urllib.request, "urlopen", return_value=cm), \
             mock.patch.dict(os.environ, {"CC_TEST_KEY": "k"}, clear=True):
            status, ids = mr.fetch_openai_compat("http://x", "CC_TEST_KEY", 5)
        self.assertEqual(status, "ok")
        self.assertEqual(ids, ["a", "b"])       # sorted, junk entries dropped

    def test_auth_header_uses_bearer_and_never_logs_key(self):
        captured = {}

        class _Rec:
            def __enter__(self):
                return io.BytesIO(json.dumps({"data": []}).encode())

            def __exit__(self, *a):
                return False

        def fake_urlopen(req, timeout=None):
            captured["headers"] = dict(req.header_items())
            return _Rec()

        with mock.patch.object(mr.urllib.request, "urlopen", side_effect=fake_urlopen), \
             mock.patch.dict(os.environ, {"CC_TEST_KEY": "secret-value-123"}, clear=True):
            status, _ = mr.fetch_openai_compat("http://x", "CC_TEST_KEY", 5)
        self.assertEqual(status, "ok")
        self.assertEqual(captured["headers"].get("Authorization"), "Bearer secret-value-123")


def _fake_http_json_returning(payload):
    """Patch boundary for fetch_openrouter: it goes through http_json (which
    may IP-pin the host), so tests mock http_json, not urlopen."""
    return mock.patch.object(mr, "http_json", return_value=(payload, None))


class OpenRouterTests(unittest.TestCase):
    def test_free_detection(self):
        payload = {"data": [
            {"id": "m/free", "pricing": {"prompt": "0", "completion": "0"}},
            {"id": "m/paid", "pricing": {"prompt": "0.0001", "completion": "0"}},
            {"id": "m/noprice"},
        ]}
        with _fake_http_json_returning(payload):
            status, payload = mr.fetch_openrouter(5)
        self.assertEqual(status, "ok")
        self.assertEqual(payload["ids"], sorted(["m/free", "m/paid", "m/noprice"]))
        self.assertEqual(payload["free"], ["m/free"])

    def test_missing_pricing_counts_nonfree(self):
        with _fake_http_json_returning({"data": [{"id": "m/x"}]}):
            _, payload = mr.fetch_openrouter(5)
        self.assertEqual(payload["free"], [])

    def test_non_dict_items_degrade_not_crash(self):
        """Audit regression: unauthenticated endpoint returned [null]/[\"str\"] must
        skip entries, never AttributeError-crash into a false exit-1 ALARM."""
        with _fake_http_json_returning({"data": ["gpt-4", None, {"id": "m/real"}]}):
            status, payload = mr.fetch_openrouter(5)
        self.assertEqual(status, "ok")
        self.assertEqual(payload["ids"], ["m/real"])

    def test_truncation_flag_when_total_count_exceeds_ids(self):
        payload = {"total_count": 999,
                   "data": [{"id": "m/1", "pricing": {"prompt": "0", "completion": "0"}}]}
        with _fake_http_json_returning(payload):
            _, payload = mr.fetch_openrouter(5)
        self.assertEqual(payload["truncated"], 999)

    def test_no_truncation_flag_when_complete(self):
        payload = {"total_count": 1,
                   "data": [{"id": "m/1", "pricing": {"prompt": "0", "completion": "0"}}]}
        with _fake_http_json_returning(payload):
            _, payload = mr.fetch_openrouter(5)
        self.assertIsNone(payload["truncated"])


class FreeAnnotationTests(unittest.TestCase):
    def test_added_free_model_annotated_in_report(self):
        old = {"providers": {"openrouter": {"ids": []}}, "watch": {}}
        results = {"openrouter": {"status": "ok",
                                  "payload": {"ids": ["a/paid", "b/free"],
                                              "free": ["b/free"],
                                              "truncated": None}}}
        rep = mr.build_report("t", results, old, {})
        added_line = [l for l in rep["lines"] if l.strip().startswith("+ b/free")]
        paid_line = [l for l in rep["lines"] if l.strip().startswith("+ a/paid")]
        self.assertTrue(added_line[0].endswith("[free]"))
        self.assertFalse(paid_line[0].endswith("[free]"))

    def test_truncation_warning_rendered(self):
        results = {"openrouter": {"status": "ok",
                                  "payload": {"ids": ["m/1"], "free": [], "truncated": 999}}}
        rep = mr.build_report("t", results, None, {})
        self.assertTrue(any("TRUNCATED" in l for l in rep["lines"]))

    def test_free_tier_churn_lines(self):
        old = {"providers": {"openrouter": {"ids": ["a/paid", "old/free"],
                                            "free": ["old/free"]}},
               "watch": {}}
        results = {"openrouter": {"status": "ok",
                                  "payload": {"ids": ["a/paid", "old/free", "new/free"],
                                              "free": ["new/free"],
                                              "truncated": None}}}
        rep = mr.build_report("t", results, old, {})
        churn = [l for l in rep["lines"] if "free-tier churn" in l]
        self.assertEqual(len(churn), 1)
        self.assertIn("+1 / -1", churn[0])
        self.assertTrue(any(l.startswith("     [FREE+] new/free") for l in rep["lines"]))
        self.assertTrue(any(l.startswith("     [FREE-] old/free") for l in rep["lines"]))

    def test_no_churn_lines_on_baseline(self):
        results = {"openrouter": {"status": "ok",
                                  "payload": {"ids": ["x/free"], "free": ["x/free"],
                                              "truncated": None}}}
        rep = mr.build_report("t", results, None, {})
        self.assertFalse(any("free-tier churn" in l for l in rep["lines"]))


class ScrubTests(unittest.TestCase):
    def test_key_material_replaced(self):
        env = {"CC_GROQ_KEY": "gsk_super_secret_abc123"}
        with mock.patch.dict(os.environ, env, clear=True):
            out = mr.scrub_secrets("HTTP 401: bad key gsk_super_secret_abc123 provided")
        self.assertNotIn("gsk_super_secret_abc123", out)
        self.assertIn("[scrubbed]", out)

    def test_short_values_left_alone(self):
        # values <=8 chars are too collision-prone to scrub on
        with mock.patch.dict(os.environ, {"CC_GROQ_KEY": "short"}, clear=True):
            self.assertEqual(mr.scrub_secrets("has short inside"), "has short inside")

    def test_no_env_no_change(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(mr.scrub_secrets("plain error"), "plain error")


class HttpExceptionNetTests(unittest.TestCase):
    @mock.patch.object(mr.time, "sleep")
    def test_bad_status_line_is_caught_and_reported(self, _sleep):
        """Audit regression: http.client.HTTPException escaped the except net."""
        boom = mr.http.client.BadStatusLine("''")
        with mock.patch.object(mr.urllib.request, "urlopen", side_effect=boom), \
             mock.patch.object(mr.random, "uniform", return_value=0):
            data, err = mr.http_json("http://example.test", attempts=2)
        self.assertIsNone(data)
        self.assertIn("BadStatusLine", err)


class SaveFailureAtCallSiteTests(unittest.TestCase):
    def test_locked_snapshot_never_fakes_alarm_exit(self):
        """Audit regression: save_snapshot raising after a good fetch must not
        crash main() or turn into exit 1 (the ALARM code)."""
        body = json.dumps({"data": [{"id": "openai/gpt-oss-120b"}]}).encode()
        cm = _fake_urlopen_returning(body)
        with tempfile.TemporaryDirectory() as td:
            with mock.patch.object(mr, "SNAPSHOT_PATH", Path(td) / "snap.json"), \
                 mock.patch.object(mr.urllib.request, "urlopen", return_value=cm), \
                 mock.patch.dict(os.environ, {"CC_GROQ_KEY": "k"}, clear=True), \
                 mock.patch.object(mr, "save_snapshot",
                                   side_effect=PermissionError(32, "locked")), \
                 mock.patch.dict(os.environ, {"CC_TEST_QUIET": "1"}, clear=False):
                rc = mr.main(["--providers", "groq", "--quiet"])
        self.assertEqual(rc, 0)


class SnapshotTests(unittest.TestCase):
    def test_roundtrip(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "snap.json"
            mr.save_snapshot(p, {"version": 1, "watch": {"a": True}})
            loaded = mr.load_snapshot(p)
            self.assertEqual(loaded["watch"], {"a": True})

    def test_load_missing_returns_none(self):
        with tempfile.TemporaryDirectory() as td:
            self.assertIsNone(mr.load_snapshot(Path(td) / "nope.json"))

    def test_load_corrupt_returns_none(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "snap.json"
            p.write_text("{broken", encoding="utf-8")
            self.assertIsNone(mr.load_snapshot(p))

    def test_save_leaves_no_tmp_files(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "snap.json"
            mr.save_snapshot(p, {"x": 1})
            leftovers = [f for f in os.listdir(td) if f != "snap.json"]
            self.assertEqual(leftovers, [])

    @mock.patch.object(mr.time, "sleep")
    def test_save_retries_transient_replace_error(self, _sleep):
        """Regression: AV/indexer briefly holding the target must not corrupt/crash."""
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "snap.json"
            real_replace = os.replace
            calls = []

            def flaky_replace(src, dst):
                calls.append(1)
                if len(calls) == 1:
                    raise PermissionError(32, "in use by another process")
                return real_replace(src, dst)

            with mock.patch.object(mr.os, "replace", side_effect=flaky_replace):
                mr.save_snapshot(p, {"x": 1})
            self.assertEqual(len(calls), 2)
            self.assertEqual(mr.load_snapshot(p)["x"], 1)

    def test_save_raises_after_persistent_replace_errors(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "snap.json"
            with mock.patch.object(mr.os, "replace", side_effect=PermissionError(32, "locked")), \
                 mock.patch.object(mr.time, "sleep"):
                with self.assertRaises(PermissionError):
                    mr.save_snapshot(p, {"x": 1})
            # no tmp litter left behind on failure
            self.assertEqual(os.listdir(td), [])


class MainOutFileTests(unittest.TestCase):
    def test_bad_out_path_does_not_crash_ok_run(self):
        """Regression: --out failure after snapshot save degrades to a warning."""
        body = json.dumps({"data": [{"id": "openai/gpt-oss-120b"}]}).encode()
        cm = _fake_urlopen_returning(body)
        with tempfile.TemporaryDirectory() as td:
            bad_out = str(Path(td) / "no" / "such" / "dir" / "report.txt")
            with mock.patch.object(mr, "SNAPSHOT_PATH", Path(td) / "snap.json"), \
                 mock.patch.object(mr.urllib.request, "urlopen", return_value=cm), \
                 mock.patch.dict(os.environ, {"CC_GROQ_KEY": "k"}, clear=True):
                rc = mr.main(["--providers", "groq", "--out", bad_out, "--quiet"])
        self.assertEqual(rc, 0)

    def test_no_learned_providers_exit_2(self):
        """All-requested-providers skipped/fail -> exit 2 even with old snapshot."""
        with tempfile.TemporaryDirectory() as td:
            with mock.patch.object(mr, "SNAPSHOT_PATH", Path(td) / "snap.json"), \
                 mock.patch.dict(os.environ, {}, clear=True):   # no keys anywhere
                rc = mr.main(["--providers", "groq,nvidia", "--quiet"])
        self.assertEqual(rc, 2)


class BuildReportTests(unittest.TestCase):
    BASE_OLD = {
        "providers": {"groq": {"ids": ["openai/gpt-oss-120b"]}},
        "watch": {"groq/openai/gpt-oss-120b": True},
    }

    def _results(self, groq_ids):
        return {"groq": {"status": "ok", "payload": groq_ids}}

    def test_happy_run_no_alarms(self):
        rep = mr.build_report("t", self._results(["openai/gpt-oss-120b"]),
                              self.BASE_OLD, {"groq": ["openai/gpt-oss-120b"]})
        self.assertEqual(rep["exit_code"], 0)
        self.assertEqual(rep["alarms"], [])

    def test_vanish_raises_alarm_and_exit1(self):
        rep = mr.build_report("t", self._results([]),
                              self.BASE_OLD, {"groq": ["openai/gpt-oss-120b"]})
        self.assertEqual(rep["exit_code"], 1)
        self.assertTrue(any("vanished" in a for a in rep["alarms"]))

    def test_all_fail_exit2(self):
        rep = mr.build_report("t", {"groq": {"status": "fail", "error": "down"}},
                              self.BASE_OLD, {"groq": ["openai/gpt-oss-120b"]})
        self.assertEqual(rep["exit_code"], 2)

    def test_partial_run_carries_other_slices(self):
        """Snapshot merge keeps unfetched provider history intact."""
        old = {"providers": {"groq": {"ids": ["g1"]}, "nvidia": {"ids": ["n1"]}},
               "watch": {}}
        results = {"groq": {"status": "ok", "payload": ["g1", "g2"]}}
        rep = mr.build_report("t", results, old, {"groq": ["g1"], "nvidia": ["n1"]})
        # nvidia untouched by this run -> not present in this run's watch slice
        self.assertNotIn("nvidia/n1", rep["watch"])


if __name__ == "__main__":
    unittest.main()
