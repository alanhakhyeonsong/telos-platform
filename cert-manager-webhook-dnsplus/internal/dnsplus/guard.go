// Package dnsplus 는 NHN Cloud DNS Plus API v1.0 클라이언트와 솔버 격리 제한(ADR 0025)을 담는다.
//
// 제한은 이 패키지 안에서 강제한다. 바깥 코드가 실수로 다른 zone·이름·타입을 넘겨도
// 레코드를 바꾸는 경로가 없다.
package dnsplus

import (
	"errors"
	"fmt"
	"strings"
)

// AllowedZone 은 솔버가 다룰 수 있는 유일한 zone 이다 (ADR 0025). 바꾸려면 ADR 을 먼저 고친다.
const AllowedZone = "telos-srep.cloud."

// ChallengePrefix 는 솔버가 다룰 수 있는 레코드 이름의 접두사다 (RFC 8555 §8.4).
const ChallengePrefix = "_acme-challenge."

// RecordType 은 솔버가 다룰 수 있는 유일한 레코드 타입이다.
const RecordType = "TXT"

const (
	maxFQDNLength  = 253
	maxLabelLength = 63
	maxKeyLength   = 128
)

// ErrForbidden 은 격리 제한에 걸린 요청이다. errors.Is 로 판별한다.
var ErrForbidden = errors.New("솔버 허용 범위 밖의 요청입니다")

// CheckZone 은 zone 이 허용 zone 과 정확히 같은지 본다. 대소문자만 무시한다.
func CheckZone(zone string) error {
	if !strings.EqualFold(zone, AllowedZone) {
		return fmt.Errorf("%w: zone %q 는 허용되지 않습니다 (허용: %s)", ErrForbidden, zone, AllowedZone)
	}
	return nil
}

// CheckChallengeName 은 fqdn 이 허용 zone 안의 `_acme-challenge.` 이름인지 본다.
// 반환값은 소문자로 맞춘 fqdn 이다.
func CheckChallengeName(fqdn string) (string, error) {
	name := strings.ToLower(fqdn)
	if len(name) > maxFQDNLength+1 {
		return "", fmt.Errorf("%w: 이름이 너무 깁니다", ErrForbidden)
	}
	if !strings.HasPrefix(name, ChallengePrefix) {
		return "", fmt.Errorf("%w: 이름 %q 가 %s 로 시작하지 않습니다", ErrForbidden, fqdn, ChallengePrefix)
	}
	if name != ChallengePrefix+AllowedZone && !strings.HasSuffix(name, "."+AllowedZone) {
		return "", fmt.Errorf("%w: 이름 %q 가 zone %s 안에 있지 않습니다", ErrForbidden, fqdn, AllowedZone)
	}
	// 접두사와 zone 사이의 라벨은 일반 호스트 라벨만 허용한다 (빈 라벨, 와일드카드, 공백 거부)
	middle := strings.TrimSuffix(strings.TrimPrefix(name, ChallengePrefix), AllowedZone)
	if middle != "" {
		for _, label := range strings.Split(strings.TrimSuffix(middle, "."), ".") {
			if !validLabel(label) {
				return "", fmt.Errorf("%w: 이름 %q 에 허용되지 않는 라벨이 있습니다", ErrForbidden, fqdn)
			}
		}
	}
	return name, nil
}

// CheckKey 는 챌린지 값이 ACME 키 인가값 형식(base64url)인지 본다. 따옴표·공백 주입을 막는다.
func CheckKey(key string) error {
	if key == "" || len(key) > maxKeyLength {
		return fmt.Errorf("%w: 챌린지 값 길이가 올바르지 않습니다", ErrForbidden)
	}
	for _, c := range key {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return fmt.Errorf("%w: 챌린지 값에 허용되지 않는 문자가 있습니다", ErrForbidden)
		}
	}
	return nil
}

func validLabel(label string) bool {
	if label == "" || len(label) > maxLabelLength || label[0] == '-' || label[len(label)-1] == '-' {
		return false
	}
	for _, c := range label {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
			return false
		}
	}
	return true
}

// quoteTXT 는 DNS Plus 에 보낼 TXT 레코드 내용이다. 값을 큰따옴표로 감싼다.
func quoteTXT(value string) string {
	return `"` + value + `"`
}

// unquoteTXT 는 DNS Plus 가 돌려준 TXT 내용을 비교용 값으로 바꾼다 (따옴표가 있든 없든 같은 값으로 본다).
func unquoteTXT(content string) string {
	s := strings.TrimSpace(content)
	if len(s) >= 2 && s[0] == '"' && s[len(s)-1] == '"' {
		return s[1 : len(s)-1]
	}
	return s
}
