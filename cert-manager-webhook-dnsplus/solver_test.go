package main

import (
	"context"
	"errors"
	"strings"
	"testing"

	whapi "github.com/cert-manager/cert-manager/pkg/acme/webhook/apis/acme/v1alpha1"
	corev1 "k8s.io/api/core/v1"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"

	"github.com/alanhakhyeonsong/telos-platform/cert-manager-webhook-dnsplus/internal/dnsplus"
)

type call struct {
	op, fqdn, value string
	ttl             int
}

type fakeTXT struct{ calls []call }

func (f *fakeTXT) AddTXTValue(_ context.Context, fqdn, value string, ttl int) (string, error) {
	f.calls = append(f.calls, call{"add", fqdn, value, ttl})
	return "created", nil
}

func (f *fakeTXT) RemoveTXTValue(_ context.Context, fqdn, value string) (string, error) {
	f.calls = append(f.calls, call{"remove", fqdn, value, 0})
	return "deleted", nil
}

func newTestSolver(ft *fakeTXT) *solver {
	s := newSolver()
	s.appkey = func(context.Context) (string, error) { return "k", nil }
	s.newClient = func(string) (txtClient, error) { return ft, nil }
	return s
}

func challenge(mod func(*whapi.ChallengeRequest)) *whapi.ChallengeRequest {
	ch := &whapi.ChallengeRequest{
		Type:         "dns-01",
		Action:       whapi.ChallengeActionPresent,
		DNSName:      "ops.telos-srep.cloud",
		Key:          "abcDEF-_123",
		ResolvedFQDN: "_acme-challenge.ops.telos-srep.cloud.",
		ResolvedZone: "telos-srep.cloud.",
	}
	if mod != nil {
		mod(ch)
	}
	return ch
}

func TestSolverName(t *testing.T) {
	if newSolver().Name() != "nhncloud-dnsplus" {
		t.Fatal("solverName 이 ClusterIssuer 값과 달라졌습니다")
	}
}

func TestPresentAndCleanUpDelegate(t *testing.T) {
	ft := &fakeTXT{}
	s := newTestSolver(ft)
	if err := s.Present(challenge(nil)); err != nil {
		t.Fatal(err)
	}
	if err := s.CleanUp(challenge(nil)); err != nil {
		t.Fatal(err)
	}
	want := []call{
		{"add", "_acme-challenge.ops.telos-srep.cloud.", "abcDEF-_123", dnsplus.DefaultTTL},
		{"remove", "_acme-challenge.ops.telos-srep.cloud.", "abcDEF-_123", 0},
	}
	if len(ft.calls) != 2 || ft.calls[0] != want[0] || ft.calls[1] != want[1] {
		t.Fatalf("calls = %+v", ft.calls)
	}
}

func TestRestrictionsRejectBeforeAnyCall(t *testing.T) {
	cases := map[string]func(*whapi.ChallengeRequest){
		"다른 zone": func(c *whapi.ChallengeRequest) {
			c.ResolvedZone = "example.com."
			c.ResolvedFQDN = "_acme-challenge.example.com."
		},
		"하위 zone":         func(c *whapi.ChallengeRequest) { c.ResolvedZone = "ops.telos-srep.cloud." },
		"zone 은 맞고 이름이 밖": func(c *whapi.ChallengeRequest) { c.ResolvedFQDN = "_acme-challenge.example.com." },
		"접두사 없음":          func(c *whapi.ChallengeRequest) { c.ResolvedFQDN = "ops.telos-srep.cloud." },
		"apex":            func(c *whapi.ChallengeRequest) { c.ResolvedFQDN = "telos-srep.cloud." },
		"http-01":         func(c *whapi.ChallengeRequest) { c.Type = "http-01" },
		"따옴표 값":           func(c *whapi.ChallengeRequest) { c.Key = `a"b` },
		"빈 값":             func(c *whapi.ChallengeRequest) { c.Key = "" },
	}
	for name, mod := range cases {
		ft := &fakeTXT{}
		s := newTestSolver(ft)
		for _, op := range []func(*whapi.ChallengeRequest) error{s.Present, s.CleanUp} {
			err := op(challenge(mod))
			if !errors.Is(err, dnsplus.ErrForbidden) {
				t.Errorf("%s: err = %v, ErrForbidden 이어야 합니다", name, err)
			}
		}
		if len(ft.calls) != 0 {
			t.Errorf("%s: DNS Plus 를 부르지 않아야 합니다: %+v", name, ft.calls)
		}
	}
}

func TestConfig(t *testing.T) {
	raw := func(s string) func(*whapi.ChallengeRequest) {
		return func(c *whapi.ChallengeRequest) { c.Config = &apiextensionsv1.JSON{Raw: []byte(s)} }
	}
	ok := map[string]int{`{}`: 60, `{"ttl":30}`: 30, `null`: 60}
	for in, ttl := range ok {
		cfg, err := validate(challenge(raw(in)))
		if err != nil || cfg.TTL != ttl {
			t.Errorf("config %s: cfg=%+v err=%v", in, cfg, err)
		}
	}
	bad := []string{`{"ttl":5}`, `{"ttl":99999}`, `{"apiKeySecretRef":{"name":"x","key":"y"}}`, `{"zone":"example.com."}`, `[1]`}
	for _, in := range bad {
		if _, err := validate(challenge(raw(in))); err == nil {
			t.Errorf("config %s 는 거부해야 합니다", in)
		}
	}
}

func TestUninitializedSolver(t *testing.T) {
	if err := newSolver().Present(challenge(nil)); err == nil {
		t.Fatal("초기화 전에는 오류여야 합니다")
	}
}

func TestSecretAppkeyReadsOwnNamespaceOnly(t *testing.T) {
	cs := fake.NewClientset(
		&corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: "dnsplus-appkey", Namespace: "telos-cert-manager-dnsplus"}, Data: map[string][]byte{"appkey": []byte(" v1 \n")}},
		&corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: "dnsplus-appkey", Namespace: "elsewhere"}, Data: map[string][]byte{"appkey": []byte("wrong")}},
	)
	get := secretAppkey(cs, "telos-cert-manager-dnsplus")
	v, err := get(context.Background())
	if err != nil || v != "v1" {
		t.Fatalf("appkey = %q, %v", v, err)
	}

	// 교체가 다음 호출에 바로 반영된다 (캐시하지 않는다)
	sec, _ := cs.CoreV1().Secrets("telos-cert-manager-dnsplus").Get(context.Background(), "dnsplus-appkey", metav1.GetOptions{})
	sec.Data["appkey"] = []byte("v2")
	if _, err := cs.CoreV1().Secrets("telos-cert-manager-dnsplus").Update(context.Background(), sec, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	if v, _ := get(context.Background()); v != "v2" {
		t.Fatalf("교체 뒤 appkey = %q", v)
	}

	if _, err := secretAppkey(cs, "missing")(context.Background()); err == nil || !strings.Contains(err.Error(), "없습니다") {
		t.Fatalf("Secret 이 없으면 오류여야 합니다: %v", err)
	}
	empty := fake.NewClientset(&corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: "dnsplus-appkey", Namespace: "ns"}, Data: map[string][]byte{"other": []byte("x")}})
	if _, err := secretAppkey(empty, "ns")(context.Background()); err == nil {
		t.Fatal("appkey 키가 없으면 오류여야 합니다")
	}
}

func TestInitializeRequiresPodNamespace(t *testing.T) {
	t.Setenv("POD_NAMESPACE", "")
	if err := newSolver().Initialize(nil, nil); err == nil {
		t.Fatal("POD_NAMESPACE 가 없으면 오류여야 합니다")
	}
}
