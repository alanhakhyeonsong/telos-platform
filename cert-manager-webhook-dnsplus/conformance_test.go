//go:build conformance

package main

// cert-manager conformance 시험 (webhook-example 의 main_test.go 와 같은 구조).
// 실제 DNS Plus 에 TXT 를 만들고 지우므로 기본 시험에서 빠진다. 실행 조건:
//   - 빌드 태그 conformance, 환경변수 TEST_ZONE_NAME=telos-srep.cloud.
//   - envtest 바이너리 경로 TEST_ASSET_ETCD, TEST_ASSET_KUBE_APISERVER, TEST_ASSET_KUBECTL
//     (없으면 upstream test/apiserver 패키지가 init 에서 panic 한다. 그래서 빌드 태그로 분리한다)
//   - appkey 는 환경변수 TELOS_DNSPLUS_APPKEY (dnsplus-sync.py 와 같은 이름). 셸 기록에 남기지 않는다
// 실행 방법은 README.md 참고.

import (
	"context"
	"errors"
	"os"
	"strings"
	"testing"

	acmetest "github.com/cert-manager/cert-manager/test/acme"
	"k8s.io/client-go/rest"
)

// conformanceSolver 는 appkey 를 Secret 대신 환경변수에서 읽는다.
// envtest 에는 솔버 네임스페이스와 Secret 이 없고, fixture 가 Initialize 를 다시 부르기 때문이다.
type conformanceSolver struct{ *solver }

func (c conformanceSolver) Initialize(_ *rest.Config, _ <-chan struct{}) error {
	c.appkey = func(context.Context) (string, error) {
		v := strings.TrimSpace(os.Getenv("TELOS_DNSPLUS_APPKEY"))
		if v == "" {
			return "", errors.New("TELOS_DNSPLUS_APPKEY 가 비어 있습니다")
		}
		return v, nil
	}
	return nil
}

func TestConformance(t *testing.T) {
	zone := os.Getenv("TEST_ZONE_NAME")
	if zone == "" {
		t.Skip("TEST_ZONE_NAME 이 없어 conformance 시험을 건너뜁니다")
	}
	fixture := acmetest.NewFixture(conformanceSolver{newSolver()},
		acmetest.SetResolvedZone(zone),
		// 기본 이름(cert-manager-dns01-tests.)과 키(123d==)는 솔버 허용 범위 밖이라 바꾼다
		acmetest.SetResolvedFQDN("_acme-challenge.conformance."+zone),
		acmetest.SetDNSChallengeKey("telos-conformance-key_0123456789"),
		acmetest.SetAllowAmbientCredentials(false),
		acmetest.SetConfig(map[string]any{}),
		acmetest.SetStrict(true),
	)
	fixture.RunConformance(t)
}
