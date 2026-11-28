#!/usr/bin/env python3
"""대상 클러스터 플랫폼 애드온 드리프트 점검 (계획 infra-solver-backup-drift D, design.md §6.4).

Alpha 애드온(cert-manager, Envoy Gateway, Gateway, ESO, Kyverno, 관측 수집기)은 Ansible 이 helm·kubectl 로 넣고 Argo CD 가 보지 않는다
(§3.3.2 1안). 이 스크립트는 누가 그 오브젝트를 바꿨는지를 API 서버의 managedFields 로 판정한다.

- changed: 허용 목록 밖의 관리자(kubectl-edit, kubectl-patch, kubectl-client-side-apply 등)가 쓴 필드가 있다.
  status 하위 리소스 갱신은 보지 않는다. 필드 이름만 출력하고 값은 출력하지 않는다(managedFields 에는 값이 없다).
- missing: 마지막 `make configure` 때 기록한 목록(inventory)에 있던 오브젝트가 없다.

Secret 은 읽지 않는다(권한도 없다). 읽기 전용(get·list)이고 서버측 dry-run 도 쓰지 않는다(dry-run 도 쓰기 권한이 필요하다).

모드
  check      점검. 결과를 JSON 한 줄씩 출력한다. 종료 코드 0 이상 없음, 1 드리프트, 2 점검 오류
  inventory  점검 대상 오브젝트 목록(JSON)을 출력한다. Ansible 이 configure 끝에 ConfigMap 으로 저장한다
  report     관리자 이름별 개수만 출력한다 (허용 목록 조정용, 실패하지 않는다)

API 접근
  클러스터 안: ServiceAccount 토큰, 메타데이터만 받는다(PartialObjectMetadataList)
  운영자 Mac: --kubectl-context <컨텍스트> (KUBECONFIG 는 환경 변수, `kubectl get --raw`)
표준 라이브러리만 쓴다.
"""
import argparse
import fnmatch
import json
import os
import ssl
import subprocess
import sys
import urllib.error
import urllib.request

SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
META_ACCEPT = "application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1,application/json"
MAX_FIELDS = 20
LOG_TAG = "addon-drift"


class ApiError(Exception):
    pass


class Api:
    """목록 조회만 한다. 없는 리소스 종류(404)는 None"""

    def __init__(self, kubectl_context=None):
        self.kubectl_context = kubectl_context
        if kubectl_context is None:
            host = os.environ.get("KUBERNETES_SERVICE_HOST")
            port = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
            if not host:
                raise ApiError("클러스터 밖이다. --kubectl-context 를 준다")
            if ":" in host:
                host = "[" + host + "]"
            self.base = "https://%s:%s" % (host, port)
            self.tls = ssl.create_default_context(cafile=os.path.join(SA_DIR, "ca.crt"))

    def list(self, path):
        if self.kubectl_context:
            r = subprocess.run(["kubectl", "--context", self.kubectl_context, "get", "--raw", path],
                               capture_output=True, text=True, timeout=60)
            if r.returncode != 0:
                if "NotFound" in r.stderr or "the server could not find the requested resource" in r.stderr:
                    return None
                raise ApiError("%s: %s" % (path, r.stderr.strip()[:200]))
            data = json.loads(r.stdout)
        else:
            with open(os.path.join(SA_DIR, "token")) as f:   # projected 토큰은 갱신되므로 매번 읽는다
                token = f.read().strip()
            req = urllib.request.Request(self.base + path,
                                         headers={"Authorization": "Bearer " + token, "Accept": META_ACCEPT})
            try:
                with urllib.request.urlopen(req, context=self.tls, timeout=30) as resp:
                    data = json.load(resp)
            except urllib.error.HTTPError as e:
                if e.code == 404:
                    return None
                raise ApiError("%s: HTTP %d" % (path, e.code))
            except (urllib.error.URLError, OSError) as e:
                raise ApiError("%s: %s" % (path, e))
        return items_metadata(data)


def items_metadata(data):
    """목록 응답 → 메타데이터 목록. 빈 목록이면 PartialObjectMetadataList 는 items 를 null 로 준다
    (W4 2026-11-28 실측: 클러스터 안 첫 실행이 TypeError). 전체 JSON(kubectl get --raw)은 [] 다"""
    return [(item or {}).get("metadata") or {} for item in (data or {}).get("items") or []]


def matches(patterns, value):
    return any(fnmatch.fnmatchcase(value or "", p) for p in patterns)


def field_paths(fields, prefix="", depth=0):
    """managedFields fieldsV1 → 읽을 수 있는 필드 경로 (값은 없다)"""
    out = []
    for key, sub in (fields or {}).items():
        if key == ".":
            continue
        if key.startswith("f:"):
            name = key[2:]
            path = prefix + ("." if prefix else "") + name
        elif key.startswith("k:"):
            path = prefix + "[" + key[2:] + "]"
        elif key.startswith("v:"):
            path = prefix + "[=" + key[2:] + "]"
        else:
            path = prefix + "." + key
        if sub and depth < 4:
            out.extend(field_paths(sub, path, depth + 1))
        else:
            out.append(path)
    return out


def in_scope_cluster(cfg, resource, meta):
    """클러스터 범위 오브젝트 중 애드온 것만: helm 릴리스 네임스페이스가 애드온 네임스페이스, 이름 목록, CRD 그룹"""
    annotations = meta.get("annotations") or {}
    if annotations.get("meta.helm.sh/release-namespace") in cfg["namespaces"]:
        return True
    if meta.get("name") in cfg.get("clusterNames", {}).get(resource, []):
        return True
    if resource == "customresourcedefinitions":
        group = (meta.get("name") or "").split(".", 1)[-1]
        return group in cfg.get("crdGroups", [])
    return False


def excluded(cfg, resource, meta):
    for rule in cfg.get("exclude", []):
        if fnmatch.fnmatchcase(resource, rule.get("resource", "*")) and \
           fnmatch.fnmatchcase(meta.get("name") or "", rule.get("name", "*")):
            return True
    return False


def collect(cfg, api):
    """점검 대상 오브젝트: (키, 리소스, 메타데이터) 목록과 없던 리소스 종류"""
    objects, absent = [], []
    for r in cfg["namespaced"]:
        for ns in cfg["namespaces"]:
            items = api.list("%s/namespaces/%s/%s" % (r["path"], ns, r["resource"]))
            if items is None:
                absent.append(r["resource"])
                break
            for meta in items:
                if not excluded(cfg, r["resource"], meta):
                    objects.append(("%s/%s|%s|%s" % (r["path"], r["resource"], ns, meta.get("name")), r["resource"], meta))
    for r in cfg["clusterScoped"]:
        items = api.list("%s/%s" % (r["path"], r["resource"]))
        if items is None:
            absent.append(r["resource"])
            continue
        for meta in items:
            if in_scope_cluster(cfg, r["resource"], meta) and not excluded(cfg, r["resource"], meta):
                objects.append(("%s/%s||%s" % (r["path"], r["resource"], meta.get("name")), r["resource"], meta))
    return objects, sorted(set(absent))


def ignored(cfg, resource, meta, manager, paths):
    """무시 규칙. fields 가 있으면 그 관리자가 가진 필드가 모두 fields 패턴에 맞을 때만 무시한다
    (예: kubectl rollout restart 의 restartedAt 주석만 가진 항목. 다른 필드도 바꿨으면 드리프트다)"""
    for rule in cfg.get("ignore", []):
        if fnmatch.fnmatchcase(resource, rule.get("resource", "*")) and \
           fnmatch.fnmatchcase(meta.get("namespace") or "", rule.get("namespace", "*")) and \
           fnmatch.fnmatchcase(meta.get("name") or "", rule.get("name", "*")) and \
           fnmatch.fnmatchcase(manager or "", rule.get("manager", "*")):
            fields = rule.get("fields")
            if not fields or (paths and all(matches(fields, p) for p in paths)):
                return True
    return False


def findings_for(cfg, resource, meta):
    out = []
    for mf in meta.get("managedFields") or []:
        manager = mf.get("manager") or ""
        if mf.get("subresource") == "status":
            continue
        if matches(cfg["allowedManagers"], manager):
            continue
        paths = field_paths(mf.get("fieldsV1"))
        if ignored(cfg, resource, meta, manager, paths):
            continue
        out.append({"finding": "changed", "resource": resource, "namespace": meta.get("namespace"),
                    "name": meta.get("name"), "manager": manager, "operation": mf.get("operation"),
                    "subresource": mf.get("subresource"), "time": mf.get("time"),
                    "fields": paths[:MAX_FIELDS], "fieldsTotal": len(paths)})
    return out


def emit(cfg, record):
    record = dict({"telos": LOG_TAG, "cluster": cfg.get("cluster")}, **record)
    print(json.dumps(record, ensure_ascii=False, sort_keys=True), flush=True)


def load_inventory(path):
    if not path or not os.path.exists(path):
        return None
    with open(path) as f:
        text = f.read().strip()
    if not text:
        return None
    return set(json.loads(text).get("objects", []))


def run(args):
    with open(args.config) as f:
        cfg = json.load(f)
    api = Api(args.kubectl_context)
    try:
        objects, absent = collect(cfg, api)
    except ApiError as e:
        emit(cfg, {"result": "error", "error": str(e)})
        return 2
    except Exception as e:   # 예상 못 한 응답 형식 등. 종료 코드 1(드리프트)과 섞이지 않게 2 로 끝낸다
        emit(cfg, {"result": "error", "error": "%s: %s" % (type(e).__name__, e)})
        return 2

    if args.mode == "inventory":
        # 설치 주체(helm, Ansible)가 쓴 오브젝트만 목록에 넣는다. 프로비저너·컨트롤러만 쓴 것(테넌트 ExternalSecret 등)은
        # 테넌트를 지우면 사라지는 것이 정상이라 missing 으로 보지 않는다
        installers = cfg.get("installerManagers", [])
        keys = []
        for key, _, meta in objects:
            owners = [mf.get("manager") or "" for mf in meta.get("managedFields") or [] if mf.get("subresource") != "status"]
            if any(matches(installers, m) for m in owners):
                keys.append(key)
        print(json.dumps({"version": 1, "objects": sorted(keys)}, ensure_ascii=False, indent=1))
        return 0

    if args.mode == "report":
        counts = {}
        for _, resource, meta in objects:
            for mf in meta.get("managedFields") or []:
                key = "%s %s%s" % (mf.get("manager"), mf.get("operation"), "/" + mf["subresource"] if mf.get("subresource") else "")
                counts[key] = counts.get(key, 0) + 1
        emit(cfg, {"result": "report", "objects": len(objects), "managers": counts})
        return 0

    findings = []
    for _, resource, meta in objects:
        findings.extend(findings_for(cfg, resource, meta))
    inventory = load_inventory(args.inventory)
    if inventory is not None:
        present = set(k for k, _, _ in objects)
        for key in sorted(inventory - present):
            path_resource, namespace, name = key.split("|", 2)
            findings.append({"finding": "missing", "resource": path_resource.rsplit("/", 1)[-1],
                             "namespace": namespace or None, "name": name})
    for f in findings:
        emit(cfg, f)
    emit(cfg, {"result": "drift" if findings else "clean", "findings": len(findings), "objects": len(objects),
               "inventory": inventory is not None, "absentResourceTypes": absent})
    return 1 if findings else 0


def main():
    p = argparse.ArgumentParser(description="대상 클러스터 플랫폼 애드온 드리프트 점검 (managedFields)")
    p.add_argument("mode", choices=["check", "inventory", "report"])
    p.add_argument("--config", required=True, help="점검 설정 JSON (Ansible 이 만든다)")
    p.add_argument("--inventory", help="configure 때 기록한 오브젝트 목록 JSON (check 만)")
    p.add_argument("--kubectl-context", help="클러스터 밖에서 kubectl 컨텍스트로 조회")
    sys.exit(run(p.parse_args()))


if __name__ == "__main__":
    main()
