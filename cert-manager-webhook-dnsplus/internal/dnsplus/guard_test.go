package dnsplus

import (
	"errors"
	"strings"
	"testing"
)

func TestCheckZone(t *testing.T) {
	cases := []struct {
		zone string
		ok   bool
	}{
		{"telos-srep.cloud.", true},
		{"TELOS-SREP.cloud.", true},
		{"telos-srep.cloud", false}, // 끝 점이 없으면 거부 (cert-manager 는 항상 끝 점을 붙인다)
		{"other.example.com.", false},
		{"sub.telos-srep.cloud.", false},
		{"cloud.", false},
		{"", false},
	}
	for _, c := range cases {
		err := CheckZone(c.zone)
		if (err == nil) != c.ok {
			t.Errorf("CheckZone(%q) err=%v, want ok=%v", c.zone, err, c.ok)
		}
		if err != nil && !errors.Is(err, ErrForbidden) {
			t.Errorf("CheckZone(%q) 오류가 ErrForbidden 이 아닙니다: %v", c.zone, err)
		}
	}
}

func TestCheckChallengeName(t *testing.T) {
	cases := []struct {
		name string
		ok   bool
	}{
		{"_acme-challenge.telos-srep.cloud.", true},
		{"_acme-challenge.ops.telos-srep.cloud.", true},
		{"_acme-challenge.team-a.apps.telos-srep.cloud.", true},
		{"_ACME-CHALLENGE.Ops.telos-srep.cloud.", true},
		{"ops.telos-srep.cloud.", false},
		{"telos-srep.cloud.", false},
		{"_acme-challenge.other.example.com.", false},
		{"_acme-challenge.evil-telos-srep.cloud.", false},
		{"_acme-challenge.telos-srep.cloud.evil.com.", false},
		{"_acme-challenge.telos-srep.cloud", false},
		{"_acme-challenge..telos-srep.cloud.", false},
		{"_acme-challenge.*.telos-srep.cloud.", false},
		{"_acme-challenge.a b.telos-srep.cloud.", false},
		{"_acme-challenge._x.telos-srep.cloud.", false},
		{"_acme-challenge.-a.telos-srep.cloud.", false},
		{"x._acme-challenge.telos-srep.cloud.", false},
		{"_acme-challenge." + strings.Repeat("a.", 130) + "telos-srep.cloud.", false},
		{"", false},
	}
	for _, c := range cases {
		got, err := CheckChallengeName(c.name)
		if (err == nil) != c.ok {
			t.Errorf("CheckChallengeName(%q) err=%v, want ok=%v", c.name, err, c.ok)
			continue
		}
		if c.ok && got != strings.ToLower(c.name) {
			t.Errorf("CheckChallengeName(%q) = %q, 소문자 이름이어야 합니다", c.name, got)
		}
		if err != nil && !errors.Is(err, ErrForbidden) {
			t.Errorf("CheckChallengeName(%q) 오류가 ErrForbidden 이 아닙니다: %v", c.name, err)
		}
	}
}

func TestCheckKey(t *testing.T) {
	ok := []string{"abcDEF012-_", strings.Repeat("a", 43)}
	bad := []string{"", `a"b`, "a b", "a;b", strings.Repeat("a", 200), "가"}
	for _, k := range ok {
		if err := CheckKey(k); err != nil {
			t.Errorf("CheckKey(%q) = %v, 허용해야 합니다", k, err)
		}
	}
	for _, k := range bad {
		if err := CheckKey(k); err == nil {
			t.Errorf("CheckKey(%q) 거부해야 합니다", k)
		}
	}
}

func TestTXTQuoting(t *testing.T) {
	if got := quoteTXT("abc"); got != `"abc"` {
		t.Errorf("quoteTXT = %s", got)
	}
	for in, want := range map[string]string{`"abc"`: "abc", "abc": "abc", ` "abc" `: "abc", `"`: `"`} {
		if got := unquoteTXT(in); got != want {
			t.Errorf("unquoteTXT(%q) = %q, want %q", in, got, want)
		}
	}
}
