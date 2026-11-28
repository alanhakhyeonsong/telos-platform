#!/usr/bin/env bash
# 관측 2차 완료 기준 검증 (ADR 0030, design.md §6.5, 계획 docs/plans/observability-phase2-portal).
#   1. 적재: 관측 Application(Prometheus·Loki·Grafana·Alloy·Tempo) Synced/Healthy, alpha Alloy, Alertmanager
#   2. 알림: Telos 규칙 그룹이 적재되고 health=ok, Prometheus → Alertmanager 전달(Watchdog), 규칙 논리 단위 시험(promtool)
#   3. OTLP 수집 경로(두 클러스터): 시험 Pod 가 같은 노드 Alloy 로 메트릭·로그·트레이스를 보내면 Management 백엔드에
#      범위 라벨(cluster, namespace, pod)과 함께 저장된다. 앱이 사칭한 namespace·cluster 는 무시된다
#   4. 수집 호스트 대조군: ingest.ops 의 OTLP 경로는 인증 없으면 401, GET 은 라우트가 없어 404
#   5. 앱 신호: 샘플 앱 요청 하나의 traceId 가 Tempo(트레이스)·Loki(로그)에 있고, 앱 지표가 Prometheus 에 있다
#   6. 빌드 트레이스: Jenkins 빌드 트레이스가 Tempo 에 있다 (최근 24시간)
#   7. alpha-kr1 노드 메모리 80% 미만
#   8. 포털 계측: 포털 응답 X-Trace-Id 가 Tempo 의 portal-api 트레이스(보낸 traceparent 는 무시), 포털 지표, 같은 요청의 JSON 로그 trace_id
#   9. 관측 저장소 인입 제한(M5): 허용 목록 밖 네임스페이스에서 저장소는 차단, Alloy 는 열림(대조군)
#  10. 알림 수신: Alertmanager 기본 수신처가 포털이고 웹훅 전송 실패가 없다
#  11. 배포 이벤트: Argo CD notifications 가 포털로 보냈고 최근 1시간 실패가 없다
#  12. Telos 전용 대시보드: ConfigMap 4종이 Grafana sidecar 로 Telos 폴더에 올라가 있고, 각 대시보드의 바탕 지표가 있다
#
# 두 클러스터에 telos-verify 네임스페이스를 만들고 끝나면 지운다. 그 밖의 리소스는 바꾸지 않는다 (샘플 앱에 GET 요청 1건).
# 관측(capability observability)이 꺼진 프로필(local)은 확인할 것이 없어 건너뛴다.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd yq "brew install yq"
require_cmd jq "brew install jq"
require_cmd openssl ""
require_cmd helm "make tools"
guard_kubeconfig

passed=0
failed=0
pass() { log "PASS $*"; passed=$((passed + 1)); }
fail() { log "FAIL $*"; failed=$((failed + 1)); }

if [[ "$(yq -r '.capabilities.observability.enabled' "$ROOT_DIR/profiles/$TELOS_PROFILE/capabilities.yaml")" != "true" ]]; then
  log "관측이 꺼진 프로필($TELOS_PROFILE)이라 건너뜁니다"
  log "PASS 0, FAIL 0"
  exit 0
fi

readonly NS="telos-verify"
readonly OBS_NS="telos-observability"
readonly PROBE_IMAGE="busybox:1.37@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"
readonly PROBE_DELAY_SEC=20      # 갓 뜬 Pod 는 Alloy k8sattributes 에 아직 없어 신호가 버려진다 (lessons-log 2026-11-26)
readonly SIGNAL_WAIT_SEC=120     # 메트릭 배치·Loki·Tempo 반영까지
readonly MEMORY_LIMIT_PCT=80
readonly GITOPS_DIR="${TELOS_GITOPS_DIR:-$ROOT_DIR/../telos-gitops}"
readonly KPS_VERSION="93.1.1"
readonly INGEST_HOST="ingest.ops.$TELOS_DOMAIN"
readonly SAMPLE_NS="app-team-sample-sample-app"
readonly SAMPLE_URL="https://sample-app.team-sample.apps.$TELOS_DOMAIN/version"
readonly PROMTOOL=(mise x aqua:prometheus/prometheus@3.16.0 -- promtool)   # 서버 Prometheus 와 같은 버전

workdir="$(mktemp -d "$TELOS_STATE_DIR/verify-observe.XXXXXX")"
cleanup() {
  pf_close_all
  rm -rf "$workdir"
  local c
  for c in "$TELOS_CTX_MGMT" "$TELOS_CTX_ALPHA"; do
    kctl "$c" delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT

pf_open PROM "$TELOS_CTX_MGMT" "$OBS_NS" svc/prometheus-kube-prometheus-prometheus 9090
pf_open LOKI "$TELOS_CTX_MGMT" "$OBS_NS" svc/loki 3100
pf_open TEMPO "$TELOS_CTX_MGMT" "$OBS_NS" svc/tempo 3200
pf_open AM "$TELOS_CTX_MGMT" "$OBS_NS" svc/prometheus-kube-prometheus-alertmanager 9093

# PromQL 결과 개수
prom_count() { curl -s -G "$PROM/api/v1/query" --data-urlencode "query=$1" | jq -r '.data.result | length' 2>/dev/null || echo 0; }
prom_value() { curl -s -G "$PROM/api/v1/query" --data-urlencode "query=$1" | jq -r '.data.result[0].value[1] // ""' 2>/dev/null || true; }
# LogQL 결과 줄 수 (최근 30분)
loki_lines() {
  curl -s -G "$LOKI/loki/api/v1/query_range" --data-urlencode "query=$1" --data-urlencode "since=30m" --data-urlencode "limit=20" \
    | jq -r '[.data.result[]?.values | length] | add // 0' 2>/dev/null || echo 0
}
# traceId 의 리소스 속성 cluster/namespace 쌍 목록 (없으면 빈 값)
tempo_scopes() {
  curl -s -H 'Accept: application/json' "$TEMPO/api/v2/traces/$1" \
    | jq -r '[.trace.resourceSpans[]? | [.resource.attributes[] | select(.key=="cluster" or .key=="namespace") | {(.key): .value.stringValue}] | add | "\(.cluster)/\(.namespace)"] | unique | join(",")' 2>/dev/null || true
}
# wait_for 에 넘기는 조건 (매번 다시 조회한다. test "$(...)" 를 넘기면 호출 때 한 번만 평가된다)
prom_value_is() { [[ "$(prom_value "$1")" == "$2" ]]; }
prom_has() { (( $(prom_count "$1") >= 1 )); }
loki_has() { (( $(loki_lines "$1") >= 1 )); }
tempo_scope_is() { [[ "$(tempo_scopes "$1")" == "$2" ]]; }
# 조건이 참이 될 때까지 기다린다: wait_for <초> <명령...>
wait_for() {
  local deadline=$((SECONDS + $1)); shift
  while (( SECONDS < deadline )); do
    "$@" && return 0
    sleep 5
  done
  return 1
}

# ---------------------------------------------------------------- 1. 적재
log "== 1. 관측 구성 적재"
for app in prometheus loki grafana alloy tempo; do
  st="$(kctl "$TELOS_CTX_MGMT" -n telos-argocd get application "$app" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)"
  if [[ "$st" == "Synced/Healthy" ]]; then pass "Application $app Synced/Healthy"; else fail "Application $app '$st'"; fi
done
ds="$(kctl "$TELOS_CTX_ALPHA" -n "$OBS_NS" get daemonset alloy -o jsonpath='{.status.numberReady}/{.status.desiredNumberScheduled}' 2>/dev/null || true)"
if [[ "$ds" =~ ^([1-9][0-9]*)/([0-9]+)$ && "${BASH_REMATCH[1]}" == "${BASH_REMATCH[2]}" ]]; then pass "$TELOS_TARGET_ID Alloy DaemonSet $ds Ready"; else fail "$TELOS_TARGET_ID Alloy DaemonSet '$ds'"; fi
for c in "$TELOS_CTX_MGMT" "$TELOS_CTX_ALPHA"; do
  pol="$(kctl "$c" -n "$OBS_NS" get svc alloy -o jsonpath='{.spec.internalTrafficPolicy} {.spec.ports[*].port}' 2>/dev/null || true)"
  if [[ "$pol" == "Local "*4317*4318* ]]; then pass "${c#telos-"$TELOS_PROFILE"-} Alloy Service OTLP 4317·4318, internalTrafficPolicy Local"; else fail "${c#telos-"$TELOS_PROFILE"-} Alloy Service '$pol'"; fi
done

# ---------------------------------------------------------------- 2. 알림
log "== 2. 알림 규칙과 Alertmanager"
rules_json="$(curl -s "$PROM/api/v1/rules" || true)"
# telos-platform: 9 + 애드온 드리프트 2 (TelosAddonDrift, TelosAddonDriftCheckMissing, ADR 0034)
for g in "telos-app-golden-signals:3" "telos-platform:11"; do
  got="$(jq -r --arg g "${g%%:*}" '[.data.groups[]? | select(.name==$g) | .rules[]] | "\(length) \([.[].health] | unique | join(","))"' <<<"${rules_json:-{\}}" 2>/dev/null || true)"
  if [[ "$got" == "${g##*:} ok" ]]; then pass "규칙 그룹 ${g%%:*}: ${g##*:}개, health=ok"; else fail "규칙 그룹 ${g%%:*}: '$got' (기대 ${g##*:}개 ok)"; fi
done
am_n="$(curl -s "$PROM/api/v1/alertmanagers" | jq -r '.data.activeAlertmanagers | length' 2>/dev/null || echo 0)"
if (( am_n >= 1 )); then pass "Prometheus 가 Alertmanager ${am_n}개에 알림을 보낸다"; else fail "Prometheus 의 활성 Alertmanager 없음"; fi
# 항상 울리는 Watchdog 이 Alertmanager 에 있으면 Prometheus → Alertmanager 전달 경로가 살아 있다
wd="$(curl -s "$AM/api/v2/alerts?filter=alertname%3D%22Watchdog%22" | jq -r 'length' 2>/dev/null || echo 0)"
if (( wd >= 1 )); then pass "Alertmanager 가 Watchdog 알림을 받음 (수신처 null)"; else fail "Alertmanager 에 Watchdog 알림 없음"; fi
# 규칙 논리: telos-gitops values 에서 렌더링한 규칙으로 단위 시험 (발화·대조군)
if helm template prometheus prometheus-community/kube-prometheus-stack --version "$KPS_VERSION" -n "$OBS_NS" \
     -f "$GITOPS_DIR/clusters/$TELOS_MGMT_ID/prometheus/values.yaml" 2>/dev/null \
   | yq ea '[select(.kind=="PrometheusRule" and (.metadata.name|test("-telos-"))) | .spec.groups[]] | {"groups": .}' > "$workdir/rules.yaml" \
   && cp "$ROOT_DIR/scripts/tests/observe-rules.test.yaml" "$workdir/" \
   && (cd "$workdir" && "${PROMTOOL[@]}" test rules observe-rules.test.yaml) > "$workdir/promtool.log" 2>&1; then
  pass "규칙 단위 시험 (5xx 비율 발화·저트래픽 대조군, Argo CD Degraded namespace 변환, alpha 지표 끊김·대조군)"
else
  fail "규칙 단위 시험 실패: $(grep -E 'FAILED|alertname:|Error' "$workdir/promtool.log" | head -3 | tr '\n' ' ')"
fi

# ---------------------------------------------------------------- 3. OTLP 수집 경로
# 시험 Pod 는 같은 노드 Alloy 로 보낸다(Service internalTrafficPolicy Local). 리소스 속성에 다른 팀 네임스페이스(app-evil-x)와
# 가짜 cluster 를 넣는다. 수집기는 이를 지우고 출발지 Pod 로 범위 라벨을 다시 정해야 한다
probe() { # 컨텍스트 클러스터ID nonce traceId spanId
  local ctx="$1" id="$2" nonce="$3" tid="$4" sid="$5" now attrs m l t send
  now="$(date +%s)"
  attrs='[{"key":"service.name","value":{"stringValue":"otlp-probe"}},{"key":"k8s.namespace.name","value":{"stringValue":"app-evil-x"}},{"key":"namespace","value":{"stringValue":"app-evil-x"}},{"key":"cluster","value":{"stringValue":"fake"}}]'
  m="$(jq -nc --argjson a "$attrs" --arg t "${now}000000000" --argjson v "$nonce" '{resourceMetrics:[{resource:{attributes:$a},scopeMetrics:[{metrics:[{name:"telos_verify_otlp_probe",gauge:{dataPoints:[{asDouble:$v,timeUnixNano:$t}]}}]}]}]}')"
  l="$(jq -nc --argjson a "$attrs" --arg t "${now}000000000" --arg tid "$tid" --arg sid "$sid" '{resourceLogs:[{resource:{attributes:$a},scopeLogs:[{logRecords:[{timeUnixNano:$t,severityText:"INFO",body:{stringValue:("verify-observe probe " + $tid)},traceId:$tid,spanId:$sid}]}]}]}')"
  t="$(jq -nc --argjson a "$attrs" --arg s "${now}000000000" --arg e "$((now + 1))000000000" --arg tid "$tid" --arg sid "$sid" '{resourceSpans:[{resource:{attributes:$a},scopeSpans:[{spans:[{traceId:$tid,spanId:$sid,name:"GET /verify-observe",kind:2,startTimeUnixNano:$s,endTimeUnixNano:$e}]}]}]}')"
  # busybox sh 는 "\$${..}" 같은 간접 확장을 다르게 해석한다. 세 요청을 따로 쓴다. 변수는 Pod 안 셸이 펼친다
  # shellcheck disable=SC2016
  send='sleep "$DELAY"; u=http://alloy.telos-observability.svc:4318/v1; h="Content-Type: application/json"; wget -q -O- --header "$h" --post-data "$M" $u/metrics && wget -q -O- --header "$h" --post-data "$L" $u/logs && wget -q -O- --header "$h" --post-data "$T" $u/traces && echo && echo PROBE-SENT'
  kctl "$ctx" delete namespace "$NS" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  kctl "$ctx" create namespace "$NS" >/dev/null
  jq -n --arg img "$PROBE_IMAGE" --arg send "$send" --arg m "$m" --arg l "$l" --arg t "$t" --arg d "$PROBE_DELAY_SEC" --arg ns "$NS" '{
    apiVersion:"v1", kind:"Pod", metadata:{name:"otlp-probe", namespace:$ns},
    spec:{restartPolicy:"Never", automountServiceAccountToken:false,
      securityContext:{runAsNonRoot:true, runAsUser:65534, seccompProfile:{type:"RuntimeDefault"}},
      containers:[{name:"probe", image:$img, command:["sh","-c",$send],
        env:[{name:"M",value:$m},{name:"L",value:$l},{name:"T",value:$t},{name:"DELAY",value:$d}],
        securityContext:{allowPrivilegeEscalation:false, capabilities:{drop:["ALL"]}},
        resources:{requests:{cpu:"10m",memory:"16Mi"},limits:{memory:"32Mi"}}}]}}' \
    | kctl "$ctx" apply -f - >/dev/null
  if kctl "$ctx" -n "$NS" wait pod/otlp-probe --for=jsonpath='{.status.phase}'=Succeeded --timeout=$((PROBE_DELAY_SEC + 120))s >/dev/null 2>&1 \
     && kctl "$ctx" -n "$NS" logs otlp-probe 2>/dev/null | grep -qx 'PROBE-SENT'; then
    pass "$id 시험 Pod 가 Alloy OTLP(HTTP)로 메트릭·로그·트레이스를 보냄"
  else
    fail "$id 시험 Pod 전송 실패: $(kctl "$ctx" -n "$NS" logs otlp-probe 2>/dev/null | tail -1)"
    return 1
  fi
}
check_probe() { # 클러스터ID nonce traceId
  local id="$1" nonce="$2" tid="$3" sel got
  sel="telos_verify_otlp_probe{cluster=\"$id\", namespace=\"$NS\", pod=\"otlp-probe\"}"
  if wait_for "$SIGNAL_WAIT_SEC" prom_value_is "$sel" "$nonce"; then
    pass "$id 메트릭이 범위 라벨 cluster=$id, namespace=$NS, pod=otlp-probe 로 저장"
  else
    fail "$id 메트릭 '$sel' 값 '$(prom_value "$sel")' (기대 $nonce)"
  fi
  if [[ "$(prom_count "telos_verify_otlp_probe{namespace=\"app-evil-x\"} or telos_verify_otlp_probe{cluster=\"fake\"}")" == "0" ]]; then
    pass "$id 사칭한 namespace·cluster 로 저장된 메트릭 없음"
  else
    fail "$id 사칭한 범위 라벨로 저장된 메트릭이 있다"
  fi
  if wait_for "$SIGNAL_WAIT_SEC" loki_has "{cluster=\"$id\", namespace=\"$NS\"} | trace_id=\"$tid\""; then
    pass "$id 로그가 범위 라벨·structured metadata trace_id 로 저장"
  else
    fail "$id 로그 trace_id=$tid 없음"
  fi
  if wait_for "$SIGNAL_WAIT_SEC" tempo_scope_is "$tid" "$id/$NS"; then
    pass "$id 트레이스가 Tempo 에 범위 속성 $id/$NS 로 저장"
  else
    got="$(tempo_scopes "$tid")"; fail "$id 트레이스 범위 '${got:-없음}' (기대 $id/$NS)"
  fi
}
for pair in "$TELOS_CTX_MGMT:$TELOS_MGMT_ID" "$TELOS_CTX_ALPHA:$TELOS_TARGET_ID"; do
  ctx="${pair%%:*}"; id="${pair##*:}"
  log "== 3. OTLP 수집 경로: $id"
  nonce="$((RANDOM * 32768 + RANDOM))"
  tid="$(openssl rand -hex 16)"; sid="$(openssl rand -hex 8)"
  if probe "$ctx" "$id" "$nonce" "$tid" "$sid"; then check_probe "$id" "$nonce" "$tid"; fi
  kctl "$ctx" delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
done

# ---------------------------------------------------------------- 4. 수집 호스트 대조군
log "== 4. 수집 호스트 $INGEST_HOST OTLP 경로 (인증 없음)"
for p in /api/v1/otlp/v1/metrics /otlp/v1/logs /v1/traces; do
  post="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST -H 'Content-Type: application/json' -d '{}' "https://$INGEST_HOST$p" || true)"
  get="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://$INGEST_HOST$p" || true)"
  if [[ "$post" == "401" && "$get" == "404" ]]; then pass "$p 인증 없는 POST 401, GET 404 (인증된 경로는 위 $TELOS_TARGET_ID 시험이 통과)"; else fail "$p POST $post, GET $get (기대 401, 404)"; fi
done

# ---------------------------------------------------------------- 5. 앱 신호 (샘플 앱)
log "== 5. 샘플 앱 요청 하나 → 지표·로그·트레이스 (같은 traceId)"
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$SAMPLE_URL" || true)"
app_tid=""
if [[ "$code" == "200" ]]; then
  sleep 2
  app_tid="$(kctl "$TELOS_CTX_ALPHA" -n "$SAMPLE_NS" logs deploy/sample-app --tail=50 2>/dev/null \
    | grep '"message":"version requested"' | tail -1 | jq -r '.traceId // ""' 2>/dev/null || true)"
fi
if [[ "$app_tid" =~ ^[0-9a-f]{32}$ ]]; then
  pass "샘플 앱 응답 200, JSON 로그에 traceId $app_tid"
  if wait_for "$SIGNAL_WAIT_SEC" tempo_scope_is "$app_tid" "$TELOS_TARGET_ID/$SAMPLE_NS"; then
    pass "같은 traceId 트레이스가 Tempo 에 ($TELOS_TARGET_ID/$SAMPLE_NS)"
  else
    fail "트레이스 $app_tid 범위 '$(tempo_scopes "$app_tid")'"
  fi
  if wait_for "$SIGNAL_WAIT_SEC" loki_has "{cluster=\"$TELOS_TARGET_ID\", namespace=\"$SAMPLE_NS\"} | trace_id=\"$app_tid\""; then
    pass "같은 traceId 로그가 Loki 에 (Alloy 가 JSON traceId 를 trace_id 로)"
  else
    fail "Loki 에 trace_id=$app_tid 로그 없음"
  fi
else
  fail "샘플 앱 응답 $code, traceId '$app_tid'"
fi
sel="http_server_requests_seconds_count{cluster=\"$TELOS_TARGET_ID\", namespace=\"$SAMPLE_NS\", job=\"team-sample/sample-app\"}"
if wait_for "$SIGNAL_WAIT_SEC" prom_has "$sel"; then pass "앱 지표(OTLP) $sel"; else fail "앱 지표 없음: $sel"; fi

# ---------------------------------------------------------------- 6. 빌드 트레이스
log "== 6. Jenkins 빌드 트레이스"
builds="$(curl -s -G "$TEMPO/api/search" --data-urlencode 'q={resource.service.name="jenkins" && name=~"BUILD .*"}' \
  --data-urlencode "start=$(( $(date +%s) - 86400 ))" --data-urlencode "end=$(date +%s)" --data-urlencode limit=5 \
  | jq -r '[.traces[]?.rootTraceName] | unique | join(", ")' 2>/dev/null || true)"
if [[ -n "$builds" ]]; then pass "최근 24시간 빌드 트레이스: $builds"; else fail "최근 24시간 Jenkins 빌드 트레이스 없음 (OTel 플러그인 설정은 Jenkins 기동 때 적용된다)"; fi

# ---------------------------------------------------------------- 7. alpha 메모리
log "== 7. $TELOS_TARGET_ID 노드 메모리"
mem="$(kctl "$TELOS_CTX_ALPHA" top node --no-headers 2>/dev/null | awk '{gsub("%","",$5); print $1" "$5}' || true)"
if [[ -z "$mem" ]]; then
  fail "$TELOS_TARGET_ID 노드 메모리를 읽지 못함 (metrics-server)"
else
  while read -r node pct; do
    if (( pct < MEMORY_LIMIT_PCT )); then pass "$node 메모리 ${pct}% (< ${MEMORY_LIMIT_PCT}%)"; else fail "$node 메모리 ${pct}% (증설 결정 필요)"; fi
  done <<<"$mem"
fi

# ---------------------------------------------------------------- 8. 포털 계측
# 계획 portal-observe-mgmt-delivery B1, ADR 0023 갱신: 응답 X-Trace-Id 가 Tempo 의 portal-api 트레이스이고, 공개 traceparent 는 받지 않는다
log "== 8. 포털 계측 (portal-api)"
readonly PORTAL_URL="https://portal.$TELOS_DOMAIN/api/me"
readonly FORGED="4bf92f3577b34da6a3ce929d0e0e4736"
portal_tid="$(curl -s -o /dev/null -D - --max-time 15 -H "traceparent: 00-$FORGED-00f067aa0ba902b7-01" "$PORTAL_URL" \
  | tr -d '\r' | awk 'tolower($1)=="x-trace-id:"{print $2}' || true)"
tempo_service() { curl -s "$TEMPO/api/v2/traces/$1" | jq -r '[.trace.resourceSpans[]?.resource.attributes[] | select(.key=="service.name") | .value.stringValue] | unique | join(",")' 2>/dev/null || true; }
tempo_service_is() { [[ "$(tempo_service "$1")" == "$2" ]]; }
if [[ "$portal_tid" =~ ^[0-9a-f]{32}$ && "$portal_tid" != "$FORGED" ]]; then
  pass "포털 응답 X-Trace-Id $portal_tid (보낸 traceparent 를 쓰지 않음)"
  if wait_for "$SIGNAL_WAIT_SEC" tempo_service_is "$portal_tid" "portal-api"; then
    pass "같은 traceId 트레이스가 Tempo 에 (service.name portal-api)"
  else
    fail "포털 트레이스 $portal_tid 서비스 '$(tempo_service "$portal_tid")'"
  fi
else
  fail "포털 X-Trace-Id '$portal_tid' (형식이 틀리거나 보낸 traceparent 와 같다)"
fi
sel='http_server_requests_seconds_count{cluster="'"$TELOS_MGMT_ID"'", namespace="app-platform-portal-api", job="platform/portal-api"}'
if prom_has "$sel"; then pass "포털 지표(OTLP) $sel"; else fail "포털 지표 없음: $sel"; fi
# 같은 요청(/api/me 401)의 로그 한 줄: portal-api 가 보안 거부를 INFO 로 남긴다(ApiSecurityProblems). 시간 창이 아니라 요청 하나로 판정한다
# (포털을 아무도 쓰지 않는 시간대에도 같은 결과, 계획 infra-solver-backup-drift V)
if [[ "$portal_tid" =~ ^[0-9a-f]{32}$ && "$portal_tid" != "$FORGED" ]] \
   && wait_for "$SIGNAL_WAIT_SEC" loki_has "{namespace=\"app-platform-portal-api\"} | trace_id=\"$portal_tid\""; then
  pass "같은 traceId 포털 JSON 로그가 Loki 에 (structured metadata trace_id)"
else
  fail "포털 로그에 trace_id=${portal_tid:-없음} 이 없다 (portal-api 보안 거부 INFO 로그, Alloy traceId → trace_id)"
fi

# ---------------------------------------------------------------- 9. 관측 저장소 인입 제한 (M5)
# 허용 목록 밖 네임스페이스(telos-verify)의 Pod 는 저장소(Prometheus·Loki·Tempo)에 닿지 못하고, 대조군 Alloy(OTLP)에는 닿는다
log "== 9. 관측 저장소 인입 제한 (NetworkPolicy observability-backends-ingress)"
# shellcheck disable=SC2016
reach='for u in $TARGETS; do if out="$(wget -q -T 5 -O /dev/null "$u" 2>&1)"; then echo "OPEN $u"; elif echo "$out" | grep -q "server returned error"; then echo "OPEN $u"; else echo "BLOCKED $u"; fi; done; echo REACH-DONE'
targets="http://prometheus-kube-prometheus-prometheus.$OBS_NS.svc:9090/-/ready http://loki.$OBS_NS.svc:3100/ready http://tempo.$OBS_NS.svc:3200/ready http://alloy.$OBS_NS.svc:4318/"
kctl "$TELOS_CTX_MGMT" delete namespace "$NS" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
kctl "$TELOS_CTX_MGMT" create namespace "$NS" >/dev/null
jq -n --arg img "$PROBE_IMAGE" --arg sh "$reach" --arg t "$targets" --arg ns "$NS" '{
  apiVersion:"v1", kind:"Pod", metadata:{name:"reach-probe", namespace:$ns},
  spec:{restartPolicy:"Never", automountServiceAccountToken:false,
    securityContext:{runAsNonRoot:true, runAsUser:65534, seccompProfile:{type:"RuntimeDefault"}},
    containers:[{name:"probe", image:$img, command:["sh","-c",$sh], env:[{name:"TARGETS",value:$t}],
      securityContext:{allowPrivilegeEscalation:false, capabilities:{drop:["ALL"]}},
      resources:{requests:{cpu:"10m",memory:"16Mi"},limits:{memory:"32Mi"}}}]}}' | kctl "$TELOS_CTX_MGMT" apply -f - >/dev/null
reach_out=""
if kctl "$TELOS_CTX_MGMT" -n "$NS" wait pod/reach-probe --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s >/dev/null 2>&1; then
  reach_out="$(kctl "$TELOS_CTX_MGMT" -n "$NS" logs reach-probe 2>/dev/null || true)"
fi
if ! grep -qx 'REACH-DONE' <<<"$reach_out"; then
  fail "도달 시험 Pod 가 끝나지 않음"
else
  for b in prometheus loki tempo; do
    if grep -q "^BLOCKED .*//$b" <<<"$reach_out"; then pass "telos-verify → $b 차단"; else fail "telos-verify → $b 가 열려 있다"; fi
  done
  if grep -q '^OPEN .*//alloy' <<<"$reach_out"; then pass "대조군: telos-verify → alloy(OTLP) 열림"; else fail "대조군 alloy 가 막혀 있다 (정책이 너무 넓다)"; fi
fi
kctl "$TELOS_CTX_MGMT" delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true

# ---------------------------------------------------------------- 10. 알림 수신 (포털)
# 계획 B3: Alertmanager 기본 수신처가 포털이고 웹훅 전송 실패가 없다
log "== 10. Alertmanager → 포털 알림 수신"
am_conf="$(curl -s "$AM/api/v2/status" | jq -r '.config.original // ""' 2>/dev/null || true)"
# 상태 API 는 웹훅 URL 을 <secret> 으로 가린다. 수신처 이름과 기본 라우트로 본다 (주소는 telos-gitops values 원본)
if grep -qx '  receiver: telos-portal' <<<"$am_conf" && grep -qx -- '- name: telos-portal' <<<"$am_conf" && grep -q 'webhook_configs' <<<"$am_conf"; then
  pass "Alertmanager 기본 수신처 telos-portal (webhook)"
else
  fail "Alertmanager 설정에 포털 수신처가 없다"
fi
am_failed="$(prom_value 'sum(increase(alertmanager_notifications_failed_total{integration="webhook"}[1h]))')"
am_sent="$(prom_value 'sum(increase(alertmanager_notifications_total{integration="webhook"}[24h]))')"
if [[ -n "$am_failed" ]] && awk -v v="$am_failed" 'BEGIN{exit !(v < 1)}'; then
  pass "웹훅 전송 실패 없음 (최근 1시간, 최근 24시간 전송 ${am_sent:-0}건)"
else
  fail "웹훅 전송 실패 '${am_failed:-값 없음}' (포털 토큰·NetworkPolicy·경로 확인)"
fi

# ---------------------------------------------------------------- 11. 배포 이벤트 (Argo CD notifications → 포털)
# 계획 B2: 테넌트 앱 동기화 이벤트를 포털로 보냈고, Application 마다 마지막 보내기가 실패로 끝나지 않았다.
# 시간 창으로 실패를 세지 않는다: 토큰 Secret 이 생기기 전 첫 보내기 실패(구축 직후 한 번)가 창 안에 남아 거짓 실패가 된다
log "== 11. Argo CD notifications → 포털 배포 이벤트"
notif_log="$(kctl "$TELOS_CTX_MGMT" -n telos-argocd logs deploy/argocd-notifications-controller --since=24h 2>/dev/null || true)"
sent="$(grep -c "Sending notification about condition .* to '{telos-portal }'" <<<"$notif_log" || true)"
last_failed="$(grep -E "Sending notification about condition .* to '\{telos-portal \}'|Failed to notify recipient \{telos-portal \}" <<<"$notif_log" \
  | jq -rs 'group_by(.resource) | map(last) | map(select(.msg | startswith("Failed"))) | map(.resource) | join(",")' 2>/dev/null || echo "?")"
if (( ${sent:-0} >= 1 )); then pass "최근 24시간 포털로 보낸 배포 이벤트 ${sent}건"; else fail "최근 24시간 포털로 보낸 배포 이벤트가 없다 (구독·트리거 확인)"; fi
if [[ -z "$last_failed" ]]; then pass "Application 마다 마지막 보내기가 실패로 끝나지 않음"; else fail "마지막 보내기가 실패: $last_failed (토큰·NetworkPolicy·경로)"; fi

# ---------------------------------------------------------------- 12. Telos 전용 대시보드
# 계획 ops-dashboards-argocd-hygiene O1. 원본은 telos-gitops clusters/mgmt-kr1/grafana/dashboards (kustomize configMapGenerator)
log "== 12. Telos 전용 대시보드"
dash_dir="/tmp/dashboards/Telos"   # sidecar FOLDER + grafana_folder 주석
loaded="$(kctl "$TELOS_CTX_MGMT" -n "$OBS_NS" exec deploy/grafana -c grafana-sc-dashboard -- ls "$dash_dir" 2>/dev/null || true)"
for d in telos-app telos-delivery telos-ci telos-observability; do
  if grep -qx "$d.json" <<<"$loaded"; then pass "대시보드 $d 가 Grafana 폴더 Telos 에 있다"; else fail "대시보드 $d 가 $dash_dir 에 없다 (ConfigMap 라벨·주석, sidecar 로그 확인)"; fi
done
# 대시보드가 비지 않으려면 바탕 지표가 있어야 한다 (앱 RED, Argo CD, Jenkins, Prometheus 자체)
for m in http_server_requests_seconds_count argocd_app_info default_jenkins_up prometheus_tsdb_head_series; do
  if (( $(prom_count "$m") >= 1 )); then pass "대시보드 바탕 지표 $m 있음"; else fail "대시보드 바탕 지표 $m 가 없다 (ServiceMonitor·수집 대상 확인)"; fi
done

log "PASS $passed, FAIL $failed"
(( failed == 0 ))
