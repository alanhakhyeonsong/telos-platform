"""dnsplus-sync.py 단위 시험. 네트워크 없이 urllib 의 urlopen 을 가짜로 바꿔 실행한다.

실행: python3 -I -m unittest discover -s scripts/tests -v   (telos-platform 디렉토리에서)
"""

import importlib.util
import io
import json
import os
import tempfile
import unittest
import urllib.error
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "dnsplus-sync.py"
spec = importlib.util.spec_from_file_location("dnsplus_sync", SCRIPT)
ds = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ds)

APPKEY = "SECRETKEY1234567890abcdef"
ZONE = "telos-srep.cloud."
ZONE_ID = "zone-telos"


class FakeResponse(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class FakeApi:
    """urlopen 대체. 요청을 모두 기록하고 recordsets 는 생성자 인자로 준다."""

    def __init__(self, recordsets=None, fail=None):
        self.requests = []  # (method, url, body)
        self.recordsets = recordsets or []
        self.fail = fail  # 예외 객체를 주면 모든 호출이 이 예외로 실패

    def __call__(self, req, timeout=None):
        body = json.loads(req.data) if req.data else None
        self.requests.append((req.get_method(), req.full_url, body))
        if self.fail:
            raise self.fail
        url = req.full_url
        if url.endswith("/zones"):
            payload = {"zoneList": [
                {"zoneName": "other.example.com.", "zoneId": "zone-other"},
                {"zoneName": ZONE, "zoneId": ZONE_ID},
            ]}
        elif "/recordsets" in url and req.get_method() == "GET":
            payload = {"recordsetList": self.recordsets}
        else:
            payload = {}
        payload["header"] = {"isSuccessful": True}
        return FakeResponse(json.dumps(payload).encode())

    def methods(self):
        return [m for m, _, _ in self.requests]


def rs(name, rtype, content, ttl=300, rid=None, extra=()):
    return {
        "recordsetId": rid or f"id-{name}-{rtype}",
        "recordsetName": f"{name}.{ZONE}" if name != "@" else ZONE,
        "recordsetType": rtype,
        "recordsetTtl": ttl,
        "recordList": [{"recordContent": c} for c in (content, *extra)],
    }


def write_decl(dirpath, body, zone=ZONE):
    p = Path(dirpath) / "dns.toml"
    p.write_text(f'zone = "{zone}"\ndefault_ttl = 300\n{body}', encoding="utf-8")
    return p


CNAME_DECL = '[[records]]\nname = "portal"\ntype = "CNAME"\nvalue = "mgmt-public-anchor.telos-srep.cloud."\n'


def run_cli(argv, api, env=None):
    env = {ds.APPKEY_ENV: APPKEY} if env is None else env
    out, err = io.StringIO(), io.StringIO()
    with mock.patch("urllib.request.urlopen", api), mock.patch.dict(os.environ, env, clear=True), \
            redirect_stdout(out), redirect_stderr(err):
        code = ds.main(argv)
    return code, out.getvalue(), err.getvalue()


class PlanApplyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.decl = write_decl(self.tmp.name, CNAME_DECL)

    def test_create_returns_2_and_makes_no_write(self):
        api = FakeApi()
        code, out, _ = run_cli(["plan", str(self.decl)], api)
        self.assertEqual(code, 2)
        self.assertIn("생성 1건", out)
        self.assertEqual(set(api.methods()), {"GET"})

    def test_update_detected(self):
        api = FakeApi([rs("portal", "CNAME", "old.telos-srep.cloud.", ttl=60)])
        code, out, _ = run_cli(["plan", str(self.decl)], api)
        self.assertEqual(code, 2)
        self.assertIn("수정 1건", out)

    def test_no_change_returns_0(self):
        api = FakeApi([rs("portal", "CNAME", "mgmt-public-anchor.telos-srep.cloud.")])
        code, out, _ = run_cli(["plan", str(self.decl)], api)
        self.assertEqual(code, 0)
        self.assertIn("생성 0건, 수정 0건", out)

    def test_apply_yes_posts_and_puts_never_deletes(self):
        decl = write_decl(self.tmp.name, CNAME_DECL + '[[records]]\nname = "sso"\ntype = "CNAME"\nvalue = "mgmt-public-anchor.telos-srep.cloud."\n')
        api = FakeApi([rs("portal", "CNAME", "old.telos-srep.cloud.", rid="rid-portal")])
        code, _, _ = run_cli(["apply", "--yes", str(decl)], api)
        self.assertEqual(code, 0)
        self.assertEqual(sorted(set(api.methods())), ["GET", "POST", "PUT"])
        self.assertNotIn("DELETE", api.methods())
        put = [r for r in api.requests if r[0] == "PUT"][0]
        self.assertTrue(put[1].endswith(f"/zones/{ZONE_ID}/recordsets/rid-portal"))
        post = [r for r in api.requests if r[0] == "POST"][0]
        self.assertEqual(post[2]["recordset"]["recordsetName"], f"sso.{ZONE}")

    def test_apply_declined_makes_no_write(self):
        api = FakeApi()
        with mock.patch("builtins.input", return_value="no"):
            code, _, _ = run_cli(["apply", str(self.decl)], api)
        self.assertEqual(code, 1)
        self.assertEqual(set(api.methods()), {"GET"})

    def test_undeclared_records_untouched_and_ns_soa_skipped(self):
        api = FakeApi([
            rs("extra", "A", "10.0.0.1"),
            rs("@", "NS", "ns.toastdns.com."),
            rs("@", "SOA", "soa-content"),
        ])
        code, _, _ = run_cli(["apply", "--yes", str(self.decl)], api)
        self.assertEqual(code, 0)
        written = [r for r in api.requests if r[0] != "GET"]
        self.assertEqual(len(written), 1)  # portal 생성 한 건뿐
        self.assertTrue(all(u.endswith("/recordsets") for _, u, _ in written))

    def test_multi_value_recordset_not_overwritten(self):
        api = FakeApi([rs("portal", "CNAME", "a.telos-srep.cloud.", extra=("b.telos-srep.cloud.",))])
        code, _, err = run_cli(["apply", "--yes", str(self.decl)], api)
        self.assertEqual(code, 1)
        self.assertNotIn("PUT", api.methods())
        self.assertIn("값이 2개", err)


class SafetyTest(unittest.TestCase):
    def test_zone_outside_allowlist_rejected_before_any_request(self):
        with tempfile.TemporaryDirectory() as d:
            decl = write_decl(d, CNAME_DECL, zone="other.example.com.")
            api = FakeApi()
            code, _, err = run_cli(["plan", str(decl)], api)
        self.assertEqual(code, 1)
        self.assertEqual(api.requests, [])
        self.assertIn("허용 목록", err)

    def test_export_other_zone_rejected(self):
        api = FakeApi()
        code, _, _ = run_cli(["export", "other.example.com."], api)
        self.assertEqual(code, 1)
        self.assertEqual(api.requests, [])

    def test_client_refuses_other_zone_and_delete(self):
        with self.assertRaises(ds.DnsPlusError):
            ds.DnsPlusClient(APPKEY, "other.example.com.")
        client = ds.DnsPlusClient(APPKEY, ZONE)
        api = FakeApi()
        with mock.patch("urllib.request.urlopen", api), self.assertRaises(ds.DnsPlusError):
            client._call("DELETE", "/zones/x/recordsets/y")
        self.assertEqual(api.requests, [])

    def test_only_allowed_zone_id_used_in_recordset_paths(self):
        api = FakeApi()
        with tempfile.TemporaryDirectory() as d:
            run_cli(["apply", "--yes", str(write_decl(d, CNAME_DECL))], api)
        rs_urls = [u for _, u, _ in api.requests if "/recordsets" in u]
        self.assertTrue(rs_urls)
        self.assertTrue(all(f"/zones/{ZONE_ID}/" in u for u in rs_urls))
        self.assertFalse(any("zone-other" in u for _, u, _ in api.requests))

    def test_export_is_read_only(self):
        api = FakeApi([rs("portal", "CNAME", "x.telos-srep.cloud."), rs("@", "NS", "ns.")])
        code, out, _ = run_cli(["export"], api)
        self.assertEqual(code, 0)
        self.assertEqual(set(api.methods()), {"GET"})
        self.assertIn('name  = "portal"', out)
        self.assertNotIn('"NS"', out)


class CredentialTest(unittest.TestCase):
    def test_env_preferred(self):
        self.assertEqual(ds.read_appkey({ds.APPKEY_ENV: "abc"}, Path("/nonexistent")), "abc")

    def _file(self, d, mode, content=f"{ds.APPKEY_ENV}={APPKEY}\n"):
        p = Path(d) / "dnsplus.env"
        p.write_text(content)
        p.chmod(mode)
        return p

    def test_file_with_loose_permission_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            for mode in (0o644, 0o640, 0o660, 0o700):
                p = self._file(d, mode)
                with self.assertRaises(ds.DnsPlusError) as cm:
                    ds.read_appkey({}, p)
                self.assertNotIn(APPKEY, str(cm.exception))

    def test_file_600_and_400_accepted(self):
        with tempfile.TemporaryDirectory() as d:
            for mode in (0o600, 0o400):
                p = self._file(d, mode)
                self.assertEqual(ds.read_appkey({}, p), APPKEY)
                p.chmod(0o600)

    def test_missing_everything_errors(self):
        with self.assertRaises(ds.DnsPlusError):
            ds.read_appkey({}, Path("/nonexistent/dnsplus.env"))


class MaskingTest(unittest.TestCase):
    def _assert_masked(self, exc):
        client = ds.DnsPlusClient(APPKEY, ZONE)
        api = FakeApi(fail=exc)
        with mock.patch("urllib.request.urlopen", api), self.assertRaises(ds.DnsPlusError) as cm:
            client.recordsets()
        self.assertNotIn(APPKEY, str(cm.exception))
        self.assertIsNone(cm.exception.__cause__)
        self.assertTrue(cm.exception.__suppress_context__)

    def test_http_error_masked(self):
        url = f"{ds.API_BASE}/{APPKEY}/zones"
        self._assert_masked(urllib.error.HTTPError(url, 401, f"bad {APPKEY}", {}, None))

    def test_url_error_masked(self):
        self._assert_masked(urllib.error.URLError(f"cannot reach {ds.API_BASE}/{APPKEY}/zones"))

    def test_api_failure_message_masked(self):
        client = ds.DnsPlusClient(APPKEY, ZONE)

        def api(req, timeout=None):
            return FakeResponse(json.dumps({"header": {"isSuccessful": False, "resultCode": -1, "resultMessage": f"key {APPKEY} invalid"}}).encode())

        with mock.patch("urllib.request.urlopen", api), self.assertRaises(ds.DnsPlusError) as cm:
            client.recordsets()
        self.assertNotIn(APPKEY, str(cm.exception))

    def test_cli_output_has_no_appkey(self):
        url = f"{ds.API_BASE}/{APPKEY}/zones"
        with tempfile.TemporaryDirectory() as d:
            decl = write_decl(d, CNAME_DECL)
            code, out, err = run_cli(["plan", str(decl)], FakeApi(fail=urllib.error.HTTPError(url, 500, "x", {}, None)))
        self.assertEqual(code, 1)
        self.assertNotIn(APPKEY, out + err)


class FromOutputTest(unittest.TestCase):
    ANCHOR = '[[records]]\nname = "mgmt-public-anchor"\ntype = "A"\nfrom_output = "mgmt-kr1.gateway_fips[mgmt-kr1-public]"\n'

    def _load(self, body):
        with tempfile.TemporaryDirectory() as d:
            err = io.StringIO()
            with redirect_stderr(err):
                zone, recs = ds.load_desired(write_decl(d, body))
        return recs, err.getvalue()

    def test_missing_terraform_dir_skips_with_warning(self):
        with mock.patch.object(ds, "TERRAFORM_ENVS_DIR", Path("/nonexistent/envs")):
            recs, err = self._load(self.ANCHOR + CNAME_DECL)
        self.assertEqual([r.name for r in recs], ["portal"])
        self.assertIn("건너뜁니다", err)

    def test_terraform_not_installed_skips(self):
        with tempfile.TemporaryDirectory() as envs:
            (Path(envs) / "mgmt-kr1").mkdir()
            with mock.patch.object(ds, "TERRAFORM_ENVS_DIR", Path(envs)), \
                    mock.patch("subprocess.run", side_effect=FileNotFoundError):
                recs, err = self._load(self.ANCHOR)
        self.assertEqual(recs, [])
        self.assertIn("terraform", err)

    def test_missing_key_skips(self):
        out = json.dumps({"gateway_fips": {"value": {"other": "1.2.3.4"}}})
        with tempfile.TemporaryDirectory() as envs:
            (Path(envs) / "mgmt-kr1").mkdir()
            with mock.patch.object(ds, "TERRAFORM_ENVS_DIR", Path(envs)), \
                    mock.patch("subprocess.run", return_value=mock.Mock(stdout=out)):
                recs, err = self._load(self.ANCHOR)
        self.assertEqual(recs, [])
        self.assertIn("건너뜁니다", err)

    def test_success_resolves_value(self):
        out = json.dumps({"gateway_fips": {"value": {"mgmt-kr1-public": "203.0.113.10"}}})
        with tempfile.TemporaryDirectory() as envs:
            (Path(envs) / "mgmt-kr1").mkdir()
            with mock.patch.object(ds, "TERRAFORM_ENVS_DIR", Path(envs)), \
                    mock.patch("subprocess.run", return_value=mock.Mock(stdout=out)) as run:
                recs, _ = self._load(self.ANCHOR)
        self.assertEqual(recs, [ds.Record("mgmt-public-anchor", "A", "203.0.113.10", 300)])
        self.assertEqual(run.call_args.args[0][-2:], ["output", "-json"])

    def test_bad_ref_format_skips(self):
        recs, err = self._load('[[records]]\nname = "x"\ntype = "A"\nfrom_output = "../../etc.passwd"\n')
        self.assertEqual(recs, [])
        self.assertIn("형식", err)

    def test_shipped_declaration_loads(self):
        decl = SCRIPT.parent.parent / "profiles" / "nhncloud" / "dns.toml"
        with mock.patch.object(ds, "TERRAFORM_ENVS_DIR", Path("/nonexistent")), redirect_stderr(io.StringIO()):
            zone, recs = ds.load_desired(decl)
        self.assertEqual(zone, ZONE)
        self.assertEqual({r.name for r in recs}, {"portal", "sso", "harbor", "*.ops", "*.apps", "_github-pages-challenge-alanhakhyeonsong"})


class TxtTest(unittest.TestCase):
    """DNS Plus 는 TXT 값을 큰따옴표로 감싼 문자열로만 받는다 (4000210, 2026-11-25 실측)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def _decl(self, value):
        return write_decl(self.tmp.name, f'[[records]]\nname = "_challenge"\ntype = "TXT"\nvalue = {json.dumps(value)}\n')

    def test_unquoted_value_is_posted_quoted(self):
        api = FakeApi()
        code, _, _ = run_cli(["apply", "--yes", str(self._decl("abc123"))], api)
        self.assertEqual(code, 0)
        posts = [body for method, _, body in api.requests if method == "POST"]
        self.assertEqual(posts[0]["recordset"]["recordList"][0]["recordContent"], '"abc123"')

    def test_already_quoted_value_kept(self):
        _, recs = ds.load_desired(self._decl('"abc123"'))
        self.assertEqual(recs[0].value, '"abc123"')

    def test_stored_quoted_value_is_no_change(self):
        api = FakeApi([rs("_challenge", "TXT", '"abc123"')])
        code, out, _ = run_cli(["plan", str(self._decl("abc123"))], api)
        self.assertEqual(code, 0)
        self.assertIn("생성 0건, 수정 0건", out)

    def test_inner_quote_rejected(self):
        with self.assertRaises(ds.DnsPlusError):
            ds.load_desired(self._decl('a"b'))

    def test_value_over_255_rejected(self):
        with self.assertRaises(ds.DnsPlusError):
            ds.load_desired(self._decl("x" * 256))

    def test_value_255_accepted(self):
        _, recs = ds.load_desired(self._decl("x" * 255))
        self.assertEqual(len(recs[0].value), 257)


if __name__ == "__main__":
    unittest.main()
