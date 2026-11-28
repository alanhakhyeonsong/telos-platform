"""addon-drift.py 단위 시험 (계획 infra-solver-backup-drift D). 클러스터 없이 가짜 API 로 판정만 본다.

실행: python3 -I -m unittest discover -s scripts/tests -v   (telos-platform 디렉토리에서)
"""

import importlib.util
import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent.parent / "ansible/roles/target_platform_addons/files/addon-drift.py"
spec = importlib.util.spec_from_file_location("addon_drift", SCRIPT)
ad = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ad)

CONFIG = {
    "cluster": "alpha-kr1",
    "namespaces": ["telos-kyverno", "telos-drift"],
    "namespaced": [{"path": "/apis/apps/v1", "resource": "deployments"},
                   {"path": "/api/v1", "resource": "configmaps"},
                   {"path": "/apis/gateway.envoyproxy.io/v1alpha1", "resource": "envoyproxies"}],
    "clusterScoped": [{"path": "/apis/rbac.authorization.k8s.io/v1", "resource": "clusterroles"},
                      {"path": "/apis/apiextensions.k8s.io/v1", "resource": "customresourcedefinitions"},
                      {"path": "/apis/gateway.networking.k8s.io/v1", "resource": "gatewayclasses"}],
    "clusterNames": {"gatewayclasses": ["telos"]},
    "crdGroups": ["gateway.networking.k8s.io"],
    "allowedManagers": ["helm", "telos-ansible", "OpenAPI-Generator", "kube-controller-manager", "kyverno*"],
    "ignore": [{"resource": "deployments", "name": "kyverno-admission-controller", "manager": "kubectl-rollout"},
               {"manager": "kubectl-rollout", "fields": ["spec.template.metadata.annotations.kubectl.kubernetes.io/restartedAt"]}],
    "installerManagers": ["helm", "telos-ansible", "telos-bootstrap", "OpenAPI-Generator"],
    "exclude": [{"resource": "configmaps", "name": "kube-root-ca.crt"}],
}


def mf(manager, operation="Update", subresource=None, fields=None):
    m = {"manager": manager, "operation": operation, "time": "2026-11-28T00:00:00Z",
         "fieldsV1": fields if fields is not None else {"f:spec": {"f:replicas": {}}}}
    if subresource:
        m["subresource"] = subresource
    return m


def obj(name, namespace=None, managers=(), annotations=None):
    meta = {"name": name, "managedFields": list(managers)}
    if namespace:
        meta["namespace"] = namespace
    if annotations:
        meta["annotations"] = annotations
    return meta


class FakeApi:
    def __init__(self, lists):
        self.lists = lists

    def list(self, path):
        return self.lists.get(path, [])


def clean_lists():
    helm_ns = {"meta.helm.sh/release-namespace": "telos-kyverno"}
    return {
        "/apis/apps/v1/namespaces/telos-kyverno/deployments": [
            obj("kyverno-admission-controller", "telos-kyverno",
                [mf("helm"), mf("kube-controller-manager", subresource="status"), mf("kubectl-rollout")])],
        "/api/v1/namespaces/telos-kyverno/configmaps": [
            obj("kube-root-ca.crt", "telos-kyverno", [mf("kubectl-edit")]),   # 제외 대상 (컨트롤러가 만든다)
            obj("kyverno", "telos-kyverno", [mf("helm")])],
        "/apis/apps/v1/namespaces/telos-drift/deployments": [],
        "/api/v1/namespaces/telos-drift/configmaps": [obj("telos-addon-drift", "telos-drift", [mf("OpenAPI-Generator")])],
        "/apis/gateway.envoyproxy.io/v1alpha1/namespaces/telos-kyverno/envoyproxies": None,   # CRD 없음
        "/apis/rbac.authorization.k8s.io/v1/clusterroles": [
            obj("kyverno:admission-controller", annotations=helm_ns, managers=[mf("helm")]),
            obj("system:aggregate-to-edit", managers=[mf("kubectl-client-side-apply")]),   # 애드온 것이 아님
            obj("other-release", annotations={"meta.helm.sh/release-namespace": "kube-system"},
                managers=[mf("kubectl-edit")])],
        "/apis/apiextensions.k8s.io/v1/customresourcedefinitions": [
            obj("gateways.gateway.networking.k8s.io", managers=[mf("telos-bootstrap", operation="Apply")]),
            obj("felixconfigurations.crd.projectcalico.org", managers=[mf("kubectl-client-side-apply")])],
        "/apis/gateway.networking.k8s.io/v1/gatewayclasses": [
            obj("telos", managers=[mf("telos-ansible", operation="Apply"), mf("envoy-gateway", subresource="status")])],
    }


def run(lists, mode="check", inventory=None):
    with tempfile.TemporaryDirectory() as d:
        cfg_path = os.path.join(d, "config.json")
        cfg = dict(CONFIG)
        cfg["allowedManagers"] = CONFIG["allowedManagers"] + ["telos-bootstrap"]
        with open(cfg_path, "w") as f:
            json.dump(cfg, f)
        args = [mode, "--config", cfg_path]
        if inventory is not None:
            inv_path = os.path.join(d, "inventory.json")
            with open(inv_path, "w") as f:
                f.write(inventory)
            args += ["--inventory", inv_path]
        out = io.StringIO()
        with mock.patch.object(ad, "Api", lambda ctx=None: FakeApi(lists)), redirect_stdout(out):
            with mock.patch("sys.argv", ["addon-drift.py"] + args):
                try:
                    ad.main()
                    code = 0
                except SystemExit as e:
                    code = e.code
        return code, out.getvalue()


def records(text):
    return [json.loads(line) for line in text.splitlines() if line.startswith("{")]


class AddonDriftTest(unittest.TestCase):
    def test_clean_state(self):
        code, out = run(clean_lists())
        self.assertEqual(code, 0, out)
        summary = records(out)[-1]
        self.assertEqual(summary["result"], "clean")
        # 범위: kyverno 배포·ConfigMap 2, drift ConfigMap 1, 클러스터 역할 1, Gateway CRD 1, GatewayClass 1
        self.assertEqual(summary["objects"], 6)
        self.assertEqual(summary["absentResourceTypes"], ["envoyproxies"])

    def test_kubectl_edit_is_drift_with_field_names_only(self):
        lists = clean_lists()
        lists["/api/v1/namespaces/telos-kyverno/configmaps"][1]["managedFields"].append(
            mf("kubectl-edit", fields={"f:data": {"f:webhooks": {}}, "f:metadata": {"f:labels": {"f:x": {}}}}))
        code, out = run(lists)
        self.assertEqual(code, 1)
        found = [r for r in records(out) if r.get("finding") == "changed"]
        self.assertEqual(len(found), 1)
        self.assertEqual((found[0]["resource"], found[0]["namespace"], found[0]["name"], found[0]["manager"]),
                         ("configmaps", "telos-kyverno", "kyverno", "kubectl-edit"))
        self.assertEqual(sorted(found[0]["fields"]), ["data.webhooks", "metadata.labels.x"])
        self.assertEqual(found[0]["cluster"], "alpha-kr1")

    def test_status_subresource_and_allowed_and_ignored_are_not_drift(self):
        # clean_lists 에 kube-controller-manager(status), helm, 무시 규칙(kubectl-rollout) 이 이미 있다
        code, _ = run(clean_lists())
        self.assertEqual(code, 0)

    def test_scale_subresource_is_drift(self):
        lists = clean_lists()
        lists["/apis/apps/v1/namespaces/telos-kyverno/deployments"][0]["managedFields"].append(mf("kubectl", subresource="scale"))
        code, out = run(lists)
        self.assertEqual(code, 1)
        self.assertEqual([r["subresource"] for r in records(out) if r.get("finding") == "changed"], ["scale"])

    def test_cluster_scope_selection(self):
        lists = clean_lists()
        # 애드온 범위 밖(다른 helm 릴리스, 시스템 역할, calico CRD)의 kubectl 변경은 보지 않는다
        code, _ = run(lists)
        self.assertEqual(code, 0)
        # 애드온 GatewayClass(이름 목록)와 Gateway CRD(그룹)의 kubectl 변경은 본다
        lists["/apis/gateway.networking.k8s.io/v1/gatewayclasses"][0]["managedFields"].append(mf("kubectl-patch"))
        lists["/apis/apiextensions.k8s.io/v1/customresourcedefinitions"][0]["managedFields"].append(mf("kubectl-edit"))
        code, out = run(lists)
        self.assertEqual(code, 1)
        names = sorted(r["name"] for r in records(out) if r.get("finding") == "changed")
        self.assertEqual(names, ["gateways.gateway.networking.k8s.io", "telos"])

    def test_inventory_round_trip_and_missing(self):
        code, inv = run(clean_lists(), mode="inventory")
        self.assertEqual(code, 0)
        keys = json.loads(inv)["objects"]
        self.assertIn("/api/v1/configmaps|telos-kyverno|kyverno", keys)
        self.assertNotIn("/api/v1/configmaps|telos-kyverno|kube-root-ca.crt", keys)
        self.assertEqual(keys, sorted(keys))
        # 대조군: 같은 상태면 missing 없음
        code, out = run(clean_lists(), inventory=inv)
        self.assertEqual(code, 0, out)
        self.assertTrue(records(out)[-1]["inventory"])
        # 오브젝트 하나 삭제
        lists = clean_lists()
        lists["/api/v1/namespaces/telos-kyverno/configmaps"].pop(1)
        code, out = run(lists, inventory=inv)
        self.assertEqual(code, 1)
        missing = [r for r in records(out) if r.get("finding") == "missing"]
        self.assertEqual([(m["resource"], m["namespace"], m["name"]) for m in missing],
                         [("configmaps", "telos-kyverno", "kyverno")])

    def test_cluster_scoped_missing_has_no_namespace(self):
        code, inv = run(clean_lists(), mode="inventory")
        lists = clean_lists()
        lists["/apis/gateway.networking.k8s.io/v1/gatewayclasses"] = []
        code, out = run(lists, inventory=inv)
        missing = [r for r in records(out) if r.get("finding") == "missing"]
        self.assertEqual([(m["resource"], m["namespace"], m["name"]) for m in missing], [("gatewayclasses", None, "telos")])

    def test_empty_inventory_skips_missing(self):
        code, out = run(clean_lists(), inventory="")
        self.assertEqual(code, 0)
        self.assertFalse(records(out)[-1]["inventory"])

    def test_report_counts_managers_and_never_fails(self):
        lists = clean_lists()
        lists["/api/v1/namespaces/telos-kyverno/configmaps"][1]["managedFields"].append(mf("kubectl-edit"))
        code, out = run(lists, mode="report")
        self.assertEqual(code, 0)
        managers = records(out)[-1]["managers"]
        self.assertEqual(managers["kubectl-edit Update"], 1)
        self.assertEqual(managers["kube-controller-manager Update/status"], 1)

    def test_api_error_is_exit_2(self):
        class Broken:
            def list(self, path):
                raise ad.ApiError("%s: HTTP 403" % path)
        with tempfile.TemporaryDirectory() as d:
            cfg_path = os.path.join(d, "c.json")
            with open(cfg_path, "w") as f:
                json.dump(CONFIG, f)
            out = io.StringIO()
            with mock.patch.object(ad, "Api", lambda ctx=None: Broken()), redirect_stdout(out), \
                 mock.patch("sys.argv", ["addon-drift.py", "check", "--config", cfg_path]):
                with self.assertRaises(SystemExit) as e:
                    ad.main()
        self.assertEqual(e.exception.code, 2)
        self.assertEqual(records(out.getvalue())[-1]["result"], "error")

    def test_field_level_ignore_only_when_all_fields_match(self):
        restart = {"f:spec": {"f:template": {"f:metadata": {"f:annotations": {
            ".": {}, "f:kubectl.kubernetes.io/restartedAt": {}}}}}}
        lists = clean_lists()
        lists["/apis/apps/v1/namespaces/telos-drift/deployments"] = [
            obj("telos-x", "telos-drift", [mf("helm"), mf("kubectl-rollout", fields=restart)])]
        code, out = run(lists)
        self.assertEqual(code, 0, out)   # rollout restart 만: 드리프트 아님
        # 같은 관리자가 다른 필드도 바꿨으면 드리프트
        both = {"f:spec": {"f:replicas": {}, "f:template": restart["f:spec"]["f:template"]}}
        lists["/apis/apps/v1/namespaces/telos-drift/deployments"] = [
            obj("telos-x", "telos-drift", [mf("helm"), mf("kubectl-rollout", fields=both)])]
        code, out = run(lists)
        self.assertEqual(code, 1)
        found = [r for r in records(out) if r.get("finding") == "changed"]
        self.assertEqual(found[0]["name"], "telos-x")
        self.assertIn("spec.replicas", found[0]["fields"])

    def test_defaults_ignore_clusterrole_aggregation_only_for_rules(self):
        # 실제 defaults 의 무시 규칙 (W4 2026-11-28: Kyverno 집계 ClusterRole 의 rules 를 집계 컨트롤러가 채운다)
        import yaml   # .venv (make lint)
        defaults = yaml.safe_load((SCRIPT.parent.parent / "defaults/main.yml").read_text())
        cfg = {"allowedManagers": defaults["target_platform_addons_drift_allowed_managers"],
               "ignore": defaults["target_platform_addons_drift_ignore"]}
        agg = "clusterrole-aggregation-controller"
        rules_only = obj("kyverno:admission-controller", managers=[mf("helm"), mf(agg, "Apply", fields={"f:rules": {}})])
        self.assertEqual(ad.findings_for(cfg, "clusterroles", rules_only), [])
        # 같은 관리자가 rules 밖(라벨)을 바꿨거나 다른 리소스면 드리프트
        labels = obj("kyverno:admission-controller", managers=[mf(agg, "Apply", fields={"f:rules": {}, "f:metadata": {"f:labels": {"f:x": {}}}})])
        self.assertEqual(len(ad.findings_for(cfg, "clusterroles", labels)), 1)
        other = obj("kyverno", "telos-kyverno", [mf(agg, "Apply", fields={"f:rules": {}})])
        self.assertEqual(len(ad.findings_for(cfg, "roles", other)), 1)

    def test_items_null_is_empty_list(self):
        # 메타데이터 전용 목록은 빈 목록을 items: null 로 준다 (W4 2026-11-28 클러스터 안 실측)
        self.assertEqual(ad.items_metadata({"kind": "PartialObjectMetadataList", "items": None}), [])
        self.assertEqual(ad.items_metadata({"items": [{"metadata": {"name": "a"}}]}), [{"name": "a"}])

    def test_unexpected_error_is_exit_2_not_drift(self):
        class Boom:
            def list(self, path):
                raise TypeError("응답 형식")
        with tempfile.TemporaryDirectory() as d:
            cfg_path = os.path.join(d, "config.json")
            with open(cfg_path, "w") as f:
                json.dump(CONFIG, f)
            out = io.StringIO()
            with mock.patch.object(ad, "Api", lambda ctx=None: Boom()), redirect_stdout(out), \
                 mock.patch("sys.argv", ["addon-drift.py", "check", "--config", cfg_path]):
                with self.assertRaises(SystemExit) as cm:
                    ad.main()
        self.assertEqual(cm.exception.code, 2)
        self.assertEqual(records(out.getvalue())[-1]["result"], "error")

    def test_inventory_skips_provisioner_only_objects(self):
        lists = clean_lists()
        lists["/api/v1/namespaces/telos-kyverno/configmaps"].append(
            obj("registry-pull-team-a", "telos-kyverno", [mf("telos-provisioner", operation="Apply"), mf("external-secrets")]))
        code, inv = run(lists, mode="inventory")
        keys = json.loads(inv)["objects"]
        self.assertNotIn("/api/v1/configmaps|telos-kyverno|registry-pull-team-a", keys)
        # 테넌트 삭제로 사라져도 missing 이 아니다
        code, out = run(clean_lists(), inventory=inv)
        self.assertEqual(code, 0, out)

    def test_field_paths_formats_list_keys(self):
        paths = ad.field_paths({"f:spec": {"f:containers": {'k:{"name":"c"}': {"f:image": {}, ".": {}}}},
                                "f:metadata": {"f:finalizers": {"v:x": {}}}})
        self.assertEqual(sorted(paths), ['metadata.finalizers[=x]', 'spec.containers[{"name":"c"}].image'])


if __name__ == "__main__":
    unittest.main()
