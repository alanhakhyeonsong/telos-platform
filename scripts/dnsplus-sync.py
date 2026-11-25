#!/usr/bin/env python3
"""DNS Plus 레코드 동기화 (선언 파일 -> NHN Cloud DNS Plus API).

Terraform provider 가 DNS Plus 를 지원하지 않아 쓰는 보완 도구다 (계획서 "DNS Plus 구성").
선언 파일(profiles/nhncloud/dns.toml)에 적힌 레코드만 생성·수정한다.

  scripts/dnsplus-sync.py plan   [파일]   읽기 전용 비교. 변경이 있으면 종료 코드 2
  scripts/dnsplus-sync.py apply  [파일]   생성·수정 (확인 질문, --yes 로 생략)
  scripts/dnsplus-sync.py export          현재 zone 레코드를 선언 형식으로 출력 (읽기 전용)

안전장치
- 삭제 기능이 없다. 선언에 없는 레코드, SOA, apex NS 는 건드리지 않는다.
- 선언 파일의 zone 이 ALLOWED_ZONES 에 없으면 API 를 부르기 전에 종료한다.
  레코드 세트 API 는 그 zone 의 zoneId 로만 호출한다 (클라이언트가 zone 하나에 묶여 있다).
- appkey 는 환경변수 TELOS_DNSPLUS_APPKEY, 없으면 $HOME/.telos/nhncloud/dnsplus.env (권한 600 또는 400).
  appkey 는 URL 에 들어가므로 오류 메시지에서 마스킹하고 출력하지 않는다.

종료 코드: 0 변경 없음 또는 반영 완료, 2 plan 에서 변경 있음, 1 오류 또는 취소
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import os
import re
import stat
import subprocess
import sys
import tomllib
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path

API_BASE = "https://dnsplus.api.nhncloudservice.com/dnsplus/v1.0/appkeys"
ALLOWED_ZONES = frozenset({"telos-srep.cloud."})
ALLOWED_METHODS = frozenset({"GET", "POST", "PUT"})  # DELETE 는 의도적으로 없다
SKIP_TYPES = frozenset({"SOA", "NS"})
MANAGED_TYPES = frozenset({"A", "AAAA", "CNAME", "TXT"})
APPKEY_ENV = "TELOS_DNSPLUS_APPKEY"
APPKEY_FILE = Path.home() / ".telos" / "nhncloud" / "dnsplus.env"
OK_FILE_MODES = (0o600, 0o400)
HTTP_TIMEOUT_SECONDS = 15
TERRAFORM_TIMEOUT_SECONDS = 60
RECORDSET_LIMIT = 3000
DEFAULT_TTL = 300
CONFIRM_WORD = "yes"
MASK = "<appkey>"

ROOT_DIR = Path(__file__).resolve().parent.parent
DEFAULT_DECLARATION = ROOT_DIR / "profiles" / "nhncloud" / "dns.toml"
TERRAFORM_ENVS_DIR = ROOT_DIR / "terraform" / "envs" / "nhncloud"

# "<env>.<output>[<key>]" 예: mgmt-kr1.gateway_fips[mgmt-kr1-public]
OUTPUT_REF_RE = re.compile(r"^(?P<env>[A-Za-z0-9][A-Za-z0-9_-]*)\.(?P<output>[A-Za-z0-9_]+)(?:\[(?P<key>[^\]]+)\])?$")


@dataclass(frozen=True)
class Record:
    name: str  # zone 기준 상대 이름 (예: portal)
    type: str
    value: str
    ttl: int


class DnsPlusError(RuntimeError):
    pass


def warn(message: str) -> None:
    print(f"경고: {message}", file=sys.stderr)


# ---------------------------------------------------------------- 자격 증명

def read_appkey(environ: dict[str, str] | None = None, path: Path = APPKEY_FILE) -> str:
    """환경변수, 없으면 권한 600/400 인 파일에서 appkey 를 읽는다. 값은 메시지에 넣지 않는다."""
    environ = os.environ if environ is None else environ
    if value := environ.get(APPKEY_ENV, "").strip():
        return value
    try:
        st = path.stat()
    except FileNotFoundError:
        raise DnsPlusError(f"appkey 가 없습니다. {APPKEY_ENV} 환경변수 또는 {path} 를 준비하세요") from None
    mode = stat.S_IMODE(st.st_mode)
    if mode not in OK_FILE_MODES:
        raise DnsPlusError(f"{path} 권한이 {oct(mode)} 입니다. chmod 600 으로 줄이세요")
    if st.st_uid != os.getuid():
        raise DnsPlusError(f"{path} 의 소유자가 현재 사용자가 아닙니다")
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, raw = line.partition("=")
        if key.strip() == APPKEY_ENV and (value := raw.strip().strip("'\"")):
            return value
    raise DnsPlusError(f"{path} 에 {APPKEY_ENV}=<값> 줄이 없습니다")


# ---------------------------------------------------------------- API

class DnsPlusClient:
    """zone 하나에 묶인 DNS Plus 클라이언트. 다른 zone 의 레코드 세트 API 를 부르는 경로가 없다."""

    def __init__(self, appkey: str, zone: str) -> None:
        if zone not in ALLOWED_ZONES:
            raise DnsPlusError(f"허용 목록에 없는 zone 입니다: {zone}")
        self._appkey = appkey
        self._zone = zone
        self._base = f"{API_BASE}/{urllib.parse.quote(appkey, safe='')}"
        self._zone_id: str | None = None

    def _mask(self, text: str) -> str:
        return text.replace(self._appkey, MASK).replace(urllib.parse.quote(self._appkey, safe=""), MASK)

    def _call(self, method: str, path: str, body: dict | None = None) -> dict:
        if method not in ALLOWED_METHODS:
            raise DnsPlusError(f"허용하지 않는 HTTP 메서드입니다: {method}")
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(
            self._base + path, data=data, method=method, headers={"Content-Type": "application/json"}
        )
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SECONDS) as resp:
                payload = json.load(resp)
        except urllib.error.HTTPError as e:
            raise DnsPlusError(f"{method} {path}: HTTP {e.code}") from None
        except (urllib.error.URLError, OSError, ValueError) as e:
            # URL 에 appkey 가 있어 예외 문자열을 마스킹하고, 원인 체인은 잇지 않는다
            raise DnsPlusError(self._mask(f"{method} {path}: {type(e).__name__} {e}")) from None
        header = payload.get("header", {})
        if not header.get("isSuccessful", False):
            raise DnsPlusError(self._mask(f"{method} {path}: {header.get('resultCode')} {header.get('resultMessage')}"))
        return payload

    @property
    def zone_id(self) -> str:
        """API 가 돌려준 zone 목록에서 이름이 정확히 같은 zone 의 id 만 쓴다."""
        if self._zone_id is None:
            for z in self._call("GET", "/zones").get("zoneList", []):
                if z.get("zoneName") == self._zone:
                    self._zone_id = z["zoneId"]
                    break
            else:
                raise DnsPlusError(f"zone 을 찾을 수 없습니다: {self._zone}")
        return self._zone_id

    def recordsets(self) -> list[dict]:
        return self._call("GET", f"/zones/{self.zone_id}/recordsets?limit={RECORDSET_LIMIT}").get("recordsetList", [])

    def create(self, rec: Record) -> None:
        body = _body(rec) | {"recordsetName": fqdn_of(rec.name, self._zone)}
        self._call("POST", f"/zones/{self.zone_id}/recordsets", {"recordset": body})

    def update(self, recordset_id: str, rec: Record) -> None:
        self._call("PUT", f"/zones/{self.zone_id}/recordsets/{urllib.parse.quote(recordset_id, safe='')}", {"recordset": _body(rec)})


def _body(rec: Record) -> dict:
    return {
        "recordsetType": rec.type,
        "recordsetTtl": rec.ttl,
        "recordList": [{"recordDisabled": False, "recordContent": rec.value}],
    }


# ---------------------------------------------------------------- 선언 파일

TXT_MAX_STRING = 255  # TXT 문자열 하나의 최대 길이 (RFC 1035). 넘는 값은 여러 문자열로 나눠야 해 지원하지 않는다


def quote_txt(name: str, value: str) -> str:
    """DNS Plus 는 TXT 값을 큰따옴표로 감싼 문자열로만 받는다(4000210 Invalid stringValue format, 2026-11-25 실측).
    선언에는 따옴표 없이 적고, 여기서 감싼다. 이미 감싼 값은 그대로 둔다."""
    inner = value[1:-1] if len(value) >= 2 and value.startswith('"') and value.endswith('"') else value
    if '"' in inner or "\\" in inner:
        raise DnsPlusError(f"{name}: TXT 값에 큰따옴표나 역슬래시를 쓸 수 없습니다")
    if len(inner) > TXT_MAX_STRING:
        raise DnsPlusError(f"{name}: TXT 값이 {TXT_MAX_STRING}자를 넘습니다")
    return f'"{inner}"'


def fqdn_of(name: str, zone: str) -> str:
    return zone if name in ("", "@") else f"{name}.{zone}"


def relative_of(fqdn: str, zone: str) -> str:
    return "@" if fqdn == zone else fqdn.removesuffix("." + zone)


def resolve_output(ref: str, cache: dict[str, dict]) -> str | None:
    """'mgmt-kr1.gateway_fips[mgmt-kr1-public]' -> terraform output 값. 못 읽으면 경고하고 None."""
    m = OUTPUT_REF_RE.match(ref)
    if not m:
        warn(f"from_output 형식이 맞지 않습니다: {ref}")
        return None
    env, output, key = m["env"], m["output"], m["key"]
    env_dir = TERRAFORM_ENVS_DIR / env
    if env not in cache:
        if not env_dir.is_dir():
            warn(f"terraform 디렉토리가 없습니다: {env_dir}")
            return None
        try:
            out = subprocess.run(
                ["terraform", f"-chdir={env_dir}", "output", "-json"],
                capture_output=True, text=True, timeout=TERRAFORM_TIMEOUT_SECONDS, check=True,
            )
            cache[env] = json.loads(out.stdout)
        except FileNotFoundError:
            warn("terraform 이 설치되어 있지 않습니다")
            return None
        except (subprocess.SubprocessError, json.JSONDecodeError):
            warn(f"terraform output 을 읽지 못했습니다: {env}")
            return None
    try:
        value = cache[env][output]["value"]
        if key is not None:
            value = value[key]
        return str(value)
    except (KeyError, TypeError):
        warn(f"terraform output 에 {ref} 가 없습니다")
        return None


def validate_zone(zone: str) -> None:
    if zone not in ALLOWED_ZONES:
        raise DnsPlusError(f"허용 목록에 없는 zone 입니다: {zone} (허용: {', '.join(sorted(ALLOWED_ZONES))})")


def load_desired(path: Path, output_cache: dict[str, dict] | None = None) -> tuple[str, list[Record]]:
    try:
        spec = tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as e:
        raise DnsPlusError(f"선언 파일을 읽지 못했습니다: {path}: {e}") from None
    zone = spec.get("zone", "")
    validate_zone(zone)
    cache = {} if output_cache is None else output_cache
    default_ttl = int(spec.get("default_ttl", DEFAULT_TTL))
    records: list[Record] = []
    for r in spec.get("records", []):
        name, rtype = r.get("name", ""), str(r.get("type", "")).upper()
        if not name or rtype not in MANAGED_TYPES:
            raise DnsPlusError(f"선언할 수 없는 레코드입니다: name={name!r} type={rtype!r} (허용 타입: {sorted(MANAGED_TYPES)})")
        if "from_output" in r:
            value = resolve_output(r["from_output"], cache)
            if value is None:
                warn(f"{name} 은 건너뜁니다 (from_output {r['from_output']})")
                continue
        else:
            value = r.get("value")
        if not value:
            raise DnsPlusError(f"{name}: value 또는 from_output 이 필요합니다")
        if rtype == "A":
            try:
                ipaddress.IPv4Address(value)
            except ValueError:
                raise DnsPlusError(f"{name}: A 레코드 값이 IPv4 가 아닙니다") from None
        if rtype == "CNAME" and not value.endswith("."):
            value += "."
        if rtype == "TXT":
            value = quote_txt(name, value)
        records.append(Record(name, rtype, value, int(r.get("ttl", default_ttl))))
    keys = [(x.name, x.type) for x in records]
    if len(keys) != len(set(keys)):
        raise DnsPlusError("같은 name/type 이 중복 선언되었습니다")
    return zone, records


# ---------------------------------------------------------------- 비교

def current_index(client: DnsPlusClient, zone: str) -> dict[tuple[str, str], tuple[str, Record, int]]:
    """(name, type) -> (recordsetId, Record, 값 개수). SOA, NS 는 제외한다."""
    index = {}
    for rs in client.recordsets():
        if rs["recordsetType"] in SKIP_TYPES:
            continue
        values = [r["recordContent"] for r in rs.get("recordList", [])]
        rec = Record(relative_of(rs["recordsetName"], zone), rs["recordsetType"], " ".join(values), int(rs["recordsetTtl"]))
        index[(rec.name, rec.type)] = (rs["recordsetId"], rec, len(values))
    return index


def diff(desired: list[Record], current: dict) -> tuple[list[Record], list[tuple[str, Record, Record]]]:
    creates, updates = [], []
    for rec in desired:
        hit = current.get((rec.name, rec.type))
        if hit is None:
            creates.append(rec)
        elif hit[1] != rec:
            if hit[2] > 1:
                # 값이 여럿인 레코드 세트를 단일 값으로 덮으면 값이 사라진다. 사람이 판단한다
                raise DnsPlusError(f"{rec.name} {rec.type} 은 값이 {hit[2]}개인 레코드 세트라 자동 수정하지 않습니다. 콘솔에서 확인하세요")
            updates.append((hit[0], hit[1], rec))
    return creates, updates


# ---------------------------------------------------------------- 명령

def cmd_plan_apply(args: argparse.Namespace, make_client=DnsPlusClient) -> int:
    zone, desired = load_desired(Path(args.file))
    client = make_client(read_appkey(), zone)
    creates, updates = diff(desired, current_index(client, zone))

    print(f"zone {zone}: 선언 {len(desired)}건, 생성 {len(creates)}건, 수정 {len(updates)}건")
    for rec in creates:
        print(f"  + {rec.name} {rec.type} {rec.value} ttl={rec.ttl}")
    for _, old, new in updates:
        print(f"  ~ {new.name} {new.type} {old.value} ttl={old.ttl} -> {new.value} ttl={new.ttl}")
    changed = bool(creates or updates)

    if args.command == "plan":
        return 2 if changed else 0
    if not changed:
        return 0
    if not args.yes:
        try:
            answer = input(f"위 변경을 DNS Plus 에 반영할까요? ({CONFIRM_WORD} 입력) ").strip()
        except EOFError:
            answer = ""
        if answer != CONFIRM_WORD:
            print("취소했습니다")
            return 1
    for rec in creates:
        client.create(rec)
    for recordset_id, _, new in updates:
        client.update(recordset_id, new)
    print("반영했습니다")
    return 0


def cmd_export(args: argparse.Namespace, make_client=DnsPlusClient) -> int:
    """현재 zone 레코드(SOA, NS 제외)를 선언 형식으로 출력한다. 읽기 전용."""
    zone = args.zone
    validate_zone(zone)
    client = make_client(read_appkey(), zone)
    lines = [
        f"# {zone} 현재 레코드 (dnsplus-sync.py export). 손으로 다듬은 뒤 선언 파일에 옮긴다.",
        "# 이 파일에 없는 레코드는 동기화 대상이 아니다 (지우지 않는다).",
        f"zone        = {json.dumps(zone)}",
        f"default_ttl = {DEFAULT_TTL}",
        "",
    ]
    for (_, _), (_, rec, _) in sorted(current_index(client, zone).items()):
        lines += [
            "[[records]]",
            f"name  = {json.dumps(rec.name)}",
            f"type  = {json.dumps(rec.type)}",
            f"value = {json.dumps(rec.value)}",
            f"ttl   = {rec.ttl}",
            "",
        ]
    print("\n".join(lines))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("plan", "apply"):
        p = sub.add_parser(name)
        p.add_argument("file", nargs="?", default=str(DEFAULT_DECLARATION))
        if name == "apply":
            p.add_argument("--yes", action="store_true", help="확인 질문 생략 (수동 승인을 이미 받은 경우에만)")
    e = sub.add_parser("export")
    e.add_argument("zone", nargs="?", default=next(iter(ALLOWED_ZONES)))
    args = parser.parse_args(argv)

    try:
        return cmd_export(args) if args.command == "export" else cmd_plan_apply(args)
    except DnsPlusError as err:
        print(f"오류: {err}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
