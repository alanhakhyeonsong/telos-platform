package dnsplus

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	testAppkey   = "TESTAPPKEY-secret-value"
	testZoneID   = "zone-telos"
	otherZoneID  = "zone-other"
	challengeFQ  = "_acme-challenge.ops.telos-srep.cloud."
	challengeKey = "key-one_AAA"
)

// fakeDNSPlus 는 dnsplus-sync.py 가 쓰는 요청·응답 형식을 흉내 내는 상태 있는 서버다.
type fakeDNSPlus struct {
	t          *testing.T
	mu         sync.Mutex
	recordsets map[string]Recordset // id -> recordset (zone-telos)
	nextID     int
	requests   []string         // "METHOD path?query"
	failures   map[string][]int // "METHOD" -> 앞에서부터 돌려줄 HTTP 상태
	resultMsg  string           // isSuccessful=false 로 돌려줄 메시지
}

func newFake(t *testing.T) (*fakeDNSPlus, *httptest.Server) {
	f := &fakeDNSPlus{t: t, recordsets: map[string]Recordset{}, failures: map[string][]int{}}
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	return f, srv
}

func (f *fakeDNSPlus) add(rs Recordset) {
	f.nextID++
	rs.RecordsetID = fmt.Sprintf("rs-%d", f.nextID)
	f.recordsets[rs.RecordsetID] = rs
}

func (f *fakeDNSPlus) mutations() []string {
	var out []string
	for _, r := range f.requests {
		if !strings.HasPrefix(r, "GET ") {
			out = append(out, r)
		}
	}
	return out
}

func (f *fakeDNSPlus) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	prefix := "/dnsplus/v1.0/appkeys/" + testAppkey
	if !strings.HasPrefix(r.URL.Path, prefix) {
		f.t.Errorf("appkey 경로가 아닙니다: %s", r.URL.Path)
		w.WriteHeader(http.StatusNotFound)
		return
	}
	path := strings.TrimPrefix(r.URL.Path, prefix)
	f.requests = append(f.requests, r.Method+" "+path+queryOf(r))
	if q := f.failures[r.Method]; len(q) > 0 {
		f.failures[r.Method] = q[1:]
		w.WriteHeader(q[0])
		return
	}
	ok := map[string]any{"isSuccessful": true, "resultCode": 0, "resultMessage": "SUCCESS"}
	if f.resultMsg != "" {
		ok = map[string]any{"isSuccessful": false, "resultCode": 4000, "resultMessage": f.resultMsg}
	}
	write := func(v map[string]any) {
		v["header"] = ok
		_ = json.NewEncoder(w).Encode(v)
	}
	zonePrefix := "/zones/" + testZoneID + "/recordsets"
	switch {
	case r.Method == http.MethodGet && path == "/zones":
		write(map[string]any{"zoneList": []map[string]string{
			{"zoneId": otherZoneID, "zoneName": "other.example.com."},
			{"zoneId": testZoneID, "zoneName": AllowedZone},
		}})
	case r.Method == http.MethodGet && path == zonePrefix:
		if r.URL.Query().Get("limit") != "3000" {
			f.t.Errorf("limit 쿼리가 없습니다: %s", r.URL.RawQuery)
		}
		list := []Recordset{}
		for _, rs := range f.recordsets {
			list = append(list, rs)
		}
		write(map[string]any{"recordsetList": list})
	case r.Method == http.MethodPost && path == zonePrefix:
		var body recordsetBody
		mustDecode(f.t, r.Body, &body)
		f.add(body.Recordset)
		write(map[string]any{})
	case r.Method == http.MethodPut && strings.HasPrefix(path, zonePrefix+"/"):
		id := strings.TrimPrefix(path, zonePrefix+"/")
		var body recordsetBody
		mustDecode(f.t, r.Body, &body)
		old, ok := f.recordsets[id]
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		old.RecordList, old.RecordsetTTL, old.RecordsetType = body.Recordset.RecordList, body.Recordset.RecordsetTTL, body.Recordset.RecordsetType
		f.recordsets[id] = old
		write(map[string]any{})
	case r.Method == http.MethodDelete && path == zonePrefix:
		for _, id := range strings.Split(r.URL.Query().Get("recordsetIdList"), ",") {
			delete(f.recordsets, id)
		}
		write(map[string]any{})
	default:
		f.t.Errorf("예상하지 못한 요청: %s %s", r.Method, r.URL.String())
		w.WriteHeader(http.StatusNotFound)
	}
}

func queryOf(r *http.Request) string {
	if r.URL.RawQuery == "" {
		return ""
	}
	return "?" + r.URL.RawQuery
}

func mustDecode(t *testing.T, r io.Reader, v any) {
	if err := json.NewDecoder(r).Decode(v); err != nil {
		t.Errorf("요청 본문 해석 실패: %v", err)
	}
}

func newTestClient(t *testing.T, srv *httptest.Server) *Client {
	c, err := NewClient(testAppkey, WithBaseURL(srv.URL+"/dnsplus/v1.0/appkeys"), WithBackoff(time.Millisecond))
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func txtValues(rs Recordset) []string {
	var out []string
	for _, r := range rs.RecordList {
		out = append(out, r.RecordContent)
	}
	return out
}

func TestAddCreatesQuotedTXT(t *testing.T) {
	f, srv := newFake(t)
	c := newTestClient(t, srv)
	action, err := c.AddTXTValue(context.Background(), challengeFQ, challengeKey, DefaultTTL)
	if err != nil || action != "created" {
		t.Fatalf("AddTXTValue = %q, %v", action, err)
	}
	if len(f.recordsets) != 1 {
		t.Fatalf("레코드 세트 수 = %d", len(f.recordsets))
	}
	for _, rs := range f.recordsets {
		if rs.RecordsetName != challengeFQ || rs.RecordsetType != "TXT" || rs.RecordsetTTL != DefaultTTL {
			t.Errorf("레코드 세트 = %+v", rs)
		}
		if got := txtValues(rs); len(got) != 1 || got[0] != `"`+challengeKey+`"` {
			t.Errorf("값 = %v", got)
		}
	}
	// 다른 zone id 로는 요청하지 않는다
	for _, r := range f.requests {
		if strings.Contains(r, otherZoneID) {
			t.Errorf("허용 밖 zone 으로 요청했습니다: %s", r)
		}
	}
}

func TestAddIsIdempotent(t *testing.T) {
	f, srv := newFake(t)
	f.add(Recordset{RecordsetName: challengeFQ, RecordsetType: "TXT", RecordsetTTL: 60, RecordList: []Record{{RecordContent: `"` + challengeKey + `"`}}})
	c := newTestClient(t, srv)
	action, err := c.AddTXTValue(context.Background(), challengeFQ, challengeKey, DefaultTTL)
	if err != nil || action != "unchanged" {
		t.Fatalf("AddTXTValue = %q, %v", action, err)
	}
	if m := f.mutations(); len(m) != 0 {
		t.Errorf("변경 요청이 없어야 합니다: %v", m)
	}
}

func TestAddAppendsToExistingRecordset(t *testing.T) {
	f, srv := newFake(t)
	f.add(Recordset{RecordsetName: challengeFQ, RecordsetType: "TXT", RecordsetTTL: 120, RecordList: []Record{{RecordContent: `"other-key"`}}})
	c := newTestClient(t, srv)
	action, err := c.AddTXTValue(context.Background(), challengeFQ, challengeKey, DefaultTTL)
	if err != nil || action != "updated" {
		t.Fatalf("AddTXTValue = %q, %v", action, err)
	}
	rs := f.recordsets["rs-1"]
	if got := txtValues(rs); len(got) != 2 || got[0] != `"other-key"` || got[1] != `"`+challengeKey+`"` {
		t.Errorf("값 = %v", got)
	}
	if rs.RecordsetTTL != 120 {
		t.Errorf("기존 TTL 을 유지해야 합니다: %d", rs.RecordsetTTL)
	}
	if m := f.mutations(); len(m) != 1 || !strings.HasPrefix(m[0], "PUT /zones/"+testZoneID+"/recordsets/rs-1") {
		t.Errorf("변경 요청 = %v", m)
	}
}

func TestRemoveKeepsOtherValues(t *testing.T) {
	f, srv := newFake(t)
	f.add(Recordset{RecordsetName: challengeFQ, RecordsetType: "TXT", RecordsetTTL: 60, RecordList: []Record{
		{RecordContent: `"other-key"`}, {RecordContent: `"` + challengeKey + `"`},
	}})
	c := newTestClient(t, srv)
	action, err := c.RemoveTXTValue(context.Background(), challengeFQ, challengeKey)
	if err != nil || action != "updated" {
		t.Fatalf("RemoveTXTValue = %q, %v", action, err)
	}
	if got := txtValues(f.recordsets["rs-1"]); len(got) != 1 || got[0] != `"other-key"` {
		t.Errorf("값 = %v", got)
	}
}

func TestRemoveLastValueDeletesOnlyThatRecordset(t *testing.T) {
	f, srv := newFake(t)
	f.add(Recordset{RecordsetName: "ops.telos-srep.cloud.", RecordsetType: "A", RecordsetTTL: 300, RecordList: []Record{{RecordContent: "192.0.2.1"}}})
	f.add(Recordset{RecordsetName: challengeFQ, RecordsetType: "TXT", RecordsetTTL: 60, RecordList: []Record{{RecordContent: challengeKey}}}) // 따옴표 없는 값도 같은 값으로 본다
	f.add(Recordset{RecordsetName: "_acme-challenge.other.telos-srep.cloud.", RecordsetType: "TXT", RecordsetTTL: 60, RecordList: []Record{{RecordContent: `"` + challengeKey + `"`}}})
	c := newTestClient(t, srv)
	action, err := c.RemoveTXTValue(context.Background(), challengeFQ, challengeKey)
	if err != nil || action != "deleted" {
		t.Fatalf("RemoveTXTValue = %q, %v", action, err)
	}
	m := f.mutations()
	if len(m) != 1 || m[0] != "DELETE /zones/"+testZoneID+"/recordsets?recordsetIdList=rs-2" {
		t.Errorf("변경 요청 = %v", m)
	}
	if _, ok := f.recordsets["rs-1"]; !ok {
		t.Error("A 레코드가 지워졌습니다")
	}
	if _, ok := f.recordsets["rs-3"]; !ok {
		t.Error("다른 챌린지 TXT 가 지워졌습니다")
	}
}

func TestRemoveAbsentIsNoop(t *testing.T) {
	f, srv := newFake(t)
	f.add(Recordset{RecordsetName: challengeFQ, RecordsetType: "TXT", RecordsetTTL: 60, RecordList: []Record{{RecordContent: `"other-key"`}}})
	c := newTestClient(t, srv)
	for _, fq := range []string{challengeFQ, "_acme-challenge.none.telos-srep.cloud."} {
		action, err := c.RemoveTXTValue(context.Background(), fq, challengeKey)
		if err != nil || action != "unchanged" {
			t.Fatalf("RemoveTXTValue(%s) = %q, %v", fq, action, err)
		}
	}
	if m := f.mutations(); len(m) != 0 {
		t.Errorf("변경 요청이 없어야 합니다: %v", m)
	}
}

func TestSameNameOtherTypeIsIgnored(t *testing.T) {
	f, srv := newFake(t)
	f.add(Recordset{RecordsetName: challengeFQ, RecordsetType: "CNAME", RecordsetTTL: 60, RecordList: []Record{{RecordContent: "x.example.com."}}})
	c := newTestClient(t, srv)
	if action, err := c.RemoveTXTValue(context.Background(), challengeFQ, challengeKey); err != nil || action != "unchanged" {
		t.Fatalf("RemoveTXTValue = %q, %v", action, err)
	}
	if _, ok := f.recordsets["rs-1"]; !ok {
		t.Error("CNAME 이 지워졌습니다")
	}
}

func TestDuplicateRecordsetsAreRefused(t *testing.T) {
	f, srv := newFake(t)
	for i := 0; i < 2; i++ {
		f.add(Recordset{RecordsetName: challengeFQ, RecordsetType: "TXT", RecordsetTTL: 60, RecordList: []Record{{RecordContent: `"` + challengeKey + `"`}}})
	}
	c := newTestClient(t, srv)
	if _, err := c.RemoveTXTValue(context.Background(), challengeFQ, challengeKey); err == nil {
		t.Fatal("레코드 세트가 둘이면 거부해야 합니다")
	}
	if m := f.mutations(); len(m) != 0 {
		t.Errorf("변경 요청이 없어야 합니다: %v", m)
	}
}

func TestForbiddenRequestsNeverReachAPI(t *testing.T) {
	f, srv := newFake(t)
	c := newTestClient(t, srv)
	names := []string{"ops.telos-srep.cloud.", "_acme-challenge.other.example.com.", "telos-srep.cloud.", "_acme-challenge.*.telos-srep.cloud."}
	for _, n := range names {
		if _, err := c.AddTXTValue(context.Background(), n, challengeKey, DefaultTTL); !errors.Is(err, ErrForbidden) {
			t.Errorf("AddTXTValue(%s) err = %v, ErrForbidden 이어야 합니다", n, err)
		}
		if _, err := c.RemoveTXTValue(context.Background(), n, challengeKey); !errors.Is(err, ErrForbidden) {
			t.Errorf("RemoveTXTValue(%s) err = %v, ErrForbidden 이어야 합니다", n, err)
		}
	}
	if _, err := c.AddTXTValue(context.Background(), challengeFQ, `x" "y`, DefaultTTL); !errors.Is(err, ErrForbidden) {
		t.Errorf("따옴표가 든 값은 거부해야 합니다: %v", err)
	}
	if len(f.requests) != 0 {
		t.Errorf("API 를 부르지 않아야 합니다: %v", f.requests)
	}
}

func TestGuardRecordsetRefusesNonChallenge(t *testing.T) {
	c, _ := NewClient(testAppkey)
	bad := []*Recordset{
		nil,
		{RecordsetID: "rs-1", RecordsetName: "ops.telos-srep.cloud.", RecordsetType: "TXT"},
		{RecordsetID: "rs-1", RecordsetName: challengeFQ, RecordsetType: "A"},
		{RecordsetID: "rs-1,rs-2", RecordsetName: challengeFQ, RecordsetType: "TXT"},
		{RecordsetID: "", RecordsetName: challengeFQ, RecordsetType: "TXT"},
	}
	for _, rs := range bad {
		if err := c.guardRecordset(rs); !errors.Is(err, ErrForbidden) {
			t.Errorf("guardRecordset(%+v) = %v", rs, err)
		}
	}
}

func TestRetryOn5xxAnd429(t *testing.T) {
	f, srv := newFake(t)
	f.failures["GET"] = []int{http.StatusBadGateway, http.StatusTooManyRequests}
	c := newTestClient(t, srv)
	if _, err := c.AddTXTValue(context.Background(), challengeFQ, challengeKey, DefaultTTL); err != nil {
		t.Fatalf("재시도 뒤 성공해야 합니다: %v", err)
	}
}

func TestGiveUpAfterMaxAttempts(t *testing.T) {
	f, srv := newFake(t)
	f.failures["GET"] = []int{500, 500, 500, 500}
	c := newTestClient(t, srv)
	_, err := c.AddTXTValue(context.Background(), challengeFQ, challengeKey, DefaultTTL)
	if err == nil || !strings.Contains(err.Error(), "HTTP 500") {
		t.Fatalf("err = %v", err)
	}
	if len(f.requests) != maxAttempts {
		t.Errorf("요청 수 = %d, want %d", len(f.requests), maxAttempts)
	}
}

func TestPostNotRetriedOn5xx(t *testing.T) {
	f, srv := newFake(t)
	f.failures["POST"] = []int{500, 500}
	c := newTestClient(t, srv)
	if _, err := c.AddTXTValue(context.Background(), challengeFQ, challengeKey, DefaultTTL); err == nil {
		t.Fatal("POST 5xx 는 오류여야 합니다")
	}
	if m := f.mutations(); len(m) != 1 {
		t.Errorf("POST 는 한 번만 보내야 합니다: %v", m)
	}
}

func TestNoRetryOn4xx(t *testing.T) {
	f, srv := newFake(t)
	f.failures["GET"] = []int{http.StatusUnauthorized}
	c := newTestClient(t, srv)
	if _, err := c.AddTXTValue(context.Background(), challengeFQ, challengeKey, DefaultTTL); err == nil {
		t.Fatal("401 은 오류여야 합니다")
	}
	if len(f.requests) != 1 {
		t.Errorf("4xx 는 재시도하지 않아야 합니다: %v", f.requests)
	}
}

func TestErrorsNeverContainAppkey(t *testing.T) {
	// API 가 돌려준 메시지에 appkey 가 섞인 경우
	f, srv := newFake(t)
	f.resultMsg = "invalid appkey " + testAppkey
	c := newTestClient(t, srv)
	_, err := c.AddTXTValue(context.Background(), challengeFQ, challengeKey, DefaultTTL)
	if err == nil || strings.Contains(err.Error(), testAppkey) {
		t.Fatalf("appkey 가 오류에 남았습니다: %v", err)
	}

	// 네트워크 오류: url.Error 는 URL(appkey 포함)을 문자열에 넣는다
	dead := httptest.NewServer(http.NotFoundHandler())
	deadURL := dead.URL
	dead.Close()
	c2, _ := NewClient(testAppkey, WithBaseURL(deadURL+"/dnsplus/v1.0/appkeys"), WithBackoff(time.Millisecond))
	_, err = c2.AddTXTValue(context.Background(), challengeFQ, challengeKey, DefaultTTL)
	if err == nil {
		t.Fatal("닫힌 서버로는 실패해야 합니다")
	}
	if strings.Contains(err.Error(), testAppkey) || strings.Contains(err.Error(), "appkeys/") {
		t.Fatalf("appkey 나 URL 이 오류에 남았습니다: %v", err)
	}

	// 오류 체인에서도 꺼낼 수 없어야 한다
	for e := err; e != nil; e = errors.Unwrap(e) {
		if strings.Contains(fmt.Sprintf("%#v", e), testAppkey) {
			t.Fatalf("오류 체인에 appkey 가 있습니다: %#v", e)
		}
	}
}

func TestEmptyAppkeyRejected(t *testing.T) {
	if _, err := NewClient("  "); err == nil {
		t.Fatal("빈 appkey 는 거부해야 합니다")
	}
}

func TestDefaultTransportVerifiesTLS(t *testing.T) {
	c, _ := NewClient(testAppkey)
	tr, ok := c.http.Transport.(*http.Transport)
	if !ok || tr.TLSClientConfig == nil || tr.TLSClientConfig.InsecureSkipVerify {
		t.Fatal("TLS 검증이 켜져 있어야 합니다")
	}
	if c.http.Timeout != requestTimeout {
		t.Errorf("타임아웃 = %v", c.http.Timeout)
	}
	if c.baseURL != DefaultBaseURL {
		t.Errorf("기준 주소 = %s", c.baseURL)
	}
}
