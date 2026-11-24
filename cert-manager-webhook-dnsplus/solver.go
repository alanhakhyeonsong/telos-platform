package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	whapi "github.com/cert-manager/cert-manager/pkg/acme/webhook/apis/acme/v1alpha1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/klog/v2"

	"github.com/alanhakhyeonsong/telos-platform/cert-manager-webhook-dnsplus/internal/dnsplus"
)

const (
	solverName = "nhncloud-dnsplus"

	// appkey Secret 은 솔버 자기 네임스페이스에만 있다 (ansible/roles/bootstrap_secrets, 이후 ESO).
	// Issuer config 로 다른 Secret 을 가리킬 수 없게 이름·키를 상수로 둔다.
	appkeySecretName = "dnsplus-appkey"
	appkeySecretKey  = "appkey"
	podNamespaceEnv  = "POD_NAMESPACE"

	dns01Type        = "dns-01"
	operationTimeout = 90 * time.Second
	minTTL           = 10
	maxTTL           = 3600
)

// solverConfig 는 Issuer 의 webhook.config 다. 없어도 된다. 비밀값 참조는 받지 않는다.
type solverConfig struct {
	// TTL 은 챌린지 TXT 의 TTL(초)이다. 기본 60, 범위 10~3600.
	TTL int `json:"ttl,omitempty"`
}

type appkeyFunc func(ctx context.Context) (string, error)
type clientFunc func(appkey string) (txtClient, error)

// txtClient 는 dnsplus.Client 의 레코드 변경 동작이다 (시험에서 바꿔 끼운다).
type txtClient interface {
	AddTXTValue(ctx context.Context, fqdn, value string, ttl int) (string, error)
	RemoveTXTValue(ctx context.Context, fqdn, value string) (string, error)
}

type solver struct {
	appkey    appkeyFunc
	newClient clientFunc

	// 같은 이름(와일드카드 + apex)의 챌린지가 동시에 오면 읽고-고쳐-쓰기가 겹친다.
	// 레플리카가 하나라 프로세스 안 잠금으로 직렬화한다.
	mu sync.Mutex
}

func newSolver() *solver {
	return &solver{
		newClient: func(appkey string) (txtClient, error) { return dnsplus.NewClient(appkey) },
	}
}

func (s *solver) Name() string { return solverName }

// Initialize 는 자기 네임스페이스의 appkey Secret 을 읽는 함수를 준비한다.
// appkey 는 캐시하지 않고 Present·CleanUp 마다 읽는다 (교체가 바로 반영된다).
func (s *solver) Initialize(kubeClientConfig *rest.Config, _ <-chan struct{}) error {
	namespace := strings.TrimSpace(os.Getenv(podNamespaceEnv))
	if namespace == "" {
		return fmt.Errorf("%s 환경변수가 비어 있습니다 (downward API 로 넣는다)", podNamespaceEnv)
	}
	cs, err := kubernetes.NewForConfig(kubeClientConfig)
	if err != nil {
		return fmt.Errorf("Kubernetes 클라이언트를 만들지 못했습니다: %w", err)
	}
	s.appkey = secretAppkey(cs, namespace)
	return nil
}

func secretAppkey(cs kubernetes.Interface, namespace string) appkeyFunc {
	return func(ctx context.Context) (string, error) {
		sec, err := cs.CoreV1().Secrets(namespace).Get(ctx, appkeySecretName, metav1.GetOptions{})
		if err != nil {
			if apierrors.IsNotFound(err) {
				return "", fmt.Errorf("Secret %s/%s 가 없습니다", namespace, appkeySecretName)
			}
			return "", fmt.Errorf("Secret %s/%s 를 읽지 못했습니다: %w", namespace, appkeySecretName, err)
		}
		v := strings.TrimSpace(string(sec.Data[appkeySecretKey]))
		if v == "" {
			return "", fmt.Errorf("Secret %s/%s 에 %s 키가 없거나 비어 있습니다", namespace, appkeySecretName, appkeySecretKey)
		}
		return v, nil
	}
}

// Present 는 챌린지 TXT 값을 만든다. 같은 값이 있으면 그대로 두고, 다른 값이 있으면 값을 더한다.
func (s *solver) Present(ch *whapi.ChallengeRequest) error {
	cfg, err := validate(ch)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), operationTimeout)
	defer cancel()
	client, err := s.client(ctx)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	action, err := client.AddTXTValue(ctx, ch.ResolvedFQDN, ch.Key, cfg.TTL)
	if err != nil {
		return fmt.Errorf("Present %s: %w", ch.ResolvedFQDN, err)
	}
	klog.InfoS("챌린지 TXT 반영", "name", ch.ResolvedFQDN, "zone", ch.ResolvedZone, "action", action, "uid", ch.UID)
	return nil
}

// CleanUp 은 이 챌린지 값만 지운다. 레코드 세트가 비면 그 `_acme-challenge.` TXT 레코드 세트만 지운다.
func (s *solver) CleanUp(ch *whapi.ChallengeRequest) error {
	if _, err := validate(ch); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), operationTimeout)
	defer cancel()
	client, err := s.client(ctx)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	action, err := client.RemoveTXTValue(ctx, ch.ResolvedFQDN, ch.Key)
	if err != nil {
		return fmt.Errorf("CleanUp %s: %w", ch.ResolvedFQDN, err)
	}
	klog.InfoS("챌린지 TXT 정리", "name", ch.ResolvedFQDN, "zone", ch.ResolvedZone, "action", action, "uid", ch.UID)
	return nil
}

func (s *solver) client(ctx context.Context) (txtClient, error) {
	if s.appkey == nil {
		return nil, errors.New("솔버가 초기화되지 않았습니다")
	}
	key, err := s.appkey(ctx)
	if err != nil {
		return nil, err
	}
	return s.newClient(key)
}

// validate 는 API 를 부르기 전에 격리 제한(ADR 0025)을 확인하고 설정을 읽는다.
func validate(ch *whapi.ChallengeRequest) (solverConfig, error) {
	cfg := solverConfig{TTL: dnsplus.DefaultTTL}
	if ch == nil {
		return cfg, errors.New("챌린지 요청이 비어 있습니다")
	}
	if ch.Type != "" && ch.Type != dns01Type {
		return cfg, fmt.Errorf("%w: 챌린지 타입 %q 는 처리하지 않습니다", dnsplus.ErrForbidden, ch.Type)
	}
	if err := dnsplus.CheckZone(ch.ResolvedZone); err != nil {
		return cfg, err
	}
	if _, err := dnsplus.CheckChallengeName(ch.ResolvedFQDN); err != nil {
		return cfg, err
	}
	if err := dnsplus.CheckKey(ch.Key); err != nil {
		return cfg, err
	}
	if ch.Config != nil && len(ch.Config.Raw) > 0 {
		dec := json.NewDecoder(bytes.NewReader(ch.Config.Raw))
		dec.DisallowUnknownFields() // secretRef 같은 필드를 조용히 무시하지 않는다
		if err := dec.Decode(&cfg); err != nil {
			return cfg, fmt.Errorf("webhook config 를 해석하지 못했습니다 (허용 필드: ttl): %v", err)
		}
		if cfg.TTL == 0 {
			cfg.TTL = dnsplus.DefaultTTL
		}
		if cfg.TTL < minTTL || cfg.TTL > maxTTL {
			return cfg, fmt.Errorf("webhook config ttl 은 %d~%d 사이여야 합니다", minTTL, maxTTL)
		}
	}
	return cfg, nil
}
