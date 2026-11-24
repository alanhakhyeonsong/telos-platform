package dnsplus

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

// DefaultBaseURL 은 DNS Plus API v1.0 기준 주소다. appkey 가 경로에 들어간다 (scripts/dnsplus-sync.py 와 같다).
const DefaultBaseURL = "https://dnsplus.api.nhncloudservice.com/dnsplus/v1.0/appkeys"

const (
	// DefaultTTL 은 챌린지 TXT 의 TTL(초)이다. DNS Plus 최소값은 10 이다.
	DefaultTTL = 60

	requestTimeout   = 15 * time.Second
	recordsetLimit   = 3000
	maxResponseBytes = 4 << 20
	maxAttempts      = 3
	initialBackoff   = 500 * time.Millisecond
	mask             = "<appkey>"
)

// Client 는 허용 zone 하나에 묶인 DNS Plus 클라이언트다. 레코드를 바꾸는 공개 메서드는
// AddTXTValue, RemoveTXTValue 둘뿐이고, 둘 다 격리 제한을 먼저 확인한다.
type Client struct {
	appkey  string
	baseURL string
	http    *http.Client
	backoff time.Duration

	mu     sync.Mutex
	zoneID string
}

// Option 은 Client 설정을 바꾼다 (시험용).
type Option func(*Client)

// WithBaseURL 은 API 기준 주소를 바꾼다. 시험에서 httptest 서버를 가리킬 때만 쓴다.
func WithBaseURL(u string) Option { return func(c *Client) { c.baseURL = strings.TrimRight(u, "/") } }

// WithHTTPClient 는 HTTP 클라이언트를 바꾼다.
func WithHTTPClient(h *http.Client) Option { return func(c *Client) { c.http = h } }

// WithBackoff 는 재시도 첫 대기 시간을 바꾼다.
func WithBackoff(d time.Duration) Option { return func(c *Client) { c.backoff = d } }

// NewClient 는 appkey 로 클라이언트를 만든다. appkey 는 어떤 오류 메시지에도 넣지 않는다.
func NewClient(appkey string, opts ...Option) (*Client, error) {
	appkey = strings.TrimSpace(appkey)
	if appkey == "" {
		return nil, errors.New("DNS Plus appkey 가 비어 있습니다")
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12}
	c := &Client{
		appkey:  appkey,
		baseURL: DefaultBaseURL,
		http:    &http.Client{Timeout: requestTimeout, Transport: transport},
		backoff: initialBackoff,
	}
	for _, o := range opts {
		o(c)
	}
	return c, nil
}

// ---------------------------------------------------------------- API 형식 (dnsplus-sync.py 와 같다)

type header struct {
	IsSuccessful  bool   `json:"isSuccessful"`
	ResultCode    int    `json:"resultCode"`
	ResultMessage string `json:"resultMessage"`
}

type zone struct {
	ZoneID   string `json:"zoneId"`
	ZoneName string `json:"zoneName"`
}

// Record 는 레코드 세트 안의 값 하나다.
type Record struct {
	RecordDisabled bool   `json:"recordDisabled"`
	RecordContent  string `json:"recordContent"`
}

// Recordset 은 DNS Plus 레코드 세트다.
type Recordset struct {
	RecordsetID   string   `json:"recordsetId,omitempty"`
	RecordsetName string   `json:"recordsetName,omitempty"`
	RecordsetType string   `json:"recordsetType"`
	RecordsetTTL  int      `json:"recordsetTtl"`
	RecordList    []Record `json:"recordList"`
}

type response struct {
	Header        header      `json:"header"`
	ZoneList      []zone      `json:"zoneList"`
	RecordsetList []Recordset `json:"recordsetList"`
}

type recordsetBody struct {
	Recordset Recordset `json:"recordset"`
}

// ---------------------------------------------------------------- 공개 동작

// AddTXTValue 는 fqdn TXT 레코드 세트에 value 를 더한다.
// 레코드 세트가 없으면 만들고, 같은 값이 있으면 아무것도 하지 않고, 다른 값만 있으면 값을 더해 수정한다
// (와일드카드와 apex 를 함께 발급할 때 같은 이름에 챌린지가 둘 생긴다).
// 반환값은 실제로 한 동작이다: "created", "updated", "unchanged".
func (c *Client) AddTXTValue(ctx context.Context, fqdn, value string, ttl int) (string, error) {
	name, err := c.check(fqdn, value)
	if err != nil {
		return "", err
	}
	zoneID, err := c.zoneIDFor(ctx)
	if err != nil {
		return "", err
	}
	rs, err := c.findTXT(ctx, zoneID, name)
	if err != nil {
		return "", err
	}
	if rs == nil {
		body := recordsetBody{Recordset: Recordset{
			RecordsetName: name,
			RecordsetType: RecordType,
			RecordsetTTL:  ttl,
			RecordList:    []Record{{RecordDisabled: false, RecordContent: quoteTXT(value)}},
		}}
		if _, err := c.call(ctx, http.MethodPost, "/zones/"+url.PathEscape(zoneID)+"/recordsets", body); err != nil {
			return "", err
		}
		return "created", nil
	}
	for _, r := range rs.RecordList {
		if unquoteTXT(r.RecordContent) == value {
			return "unchanged", nil
		}
	}
	records := append(append([]Record{}, rs.RecordList...), Record{RecordDisabled: false, RecordContent: quoteTXT(value)})
	if err := c.updateTXT(ctx, zoneID, rs, records); err != nil {
		return "", err
	}
	return "updated", nil
}

// RemoveTXTValue 는 fqdn TXT 레코드 세트에서 value 만 뺀다. 남는 값이 없으면 레코드 세트를 지운다.
// 레코드 세트나 값이 없으면 아무것도 하지 않는다. 반환값: "deleted", "updated", "unchanged".
func (c *Client) RemoveTXTValue(ctx context.Context, fqdn, value string) (string, error) {
	name, err := c.check(fqdn, value)
	if err != nil {
		return "", err
	}
	zoneID, err := c.zoneIDFor(ctx)
	if err != nil {
		return "", err
	}
	rs, err := c.findTXT(ctx, zoneID, name)
	if err != nil {
		return "", err
	}
	if rs == nil {
		return "unchanged", nil
	}
	remaining := make([]Record, 0, len(rs.RecordList))
	for _, r := range rs.RecordList {
		if unquoteTXT(r.RecordContent) != value {
			remaining = append(remaining, r)
		}
	}
	switch {
	case len(remaining) == len(rs.RecordList):
		return "unchanged", nil
	case len(remaining) > 0:
		if err := c.updateTXT(ctx, zoneID, rs, remaining); err != nil {
			return "", err
		}
		return "updated", nil
	default:
		if err := c.deleteChallengeRecordset(ctx, zoneID, rs); err != nil {
			return "", err
		}
		return "deleted", nil
	}
}

// ---------------------------------------------------------------- 내부

func (c *Client) check(fqdn, value string) (string, error) {
	name, err := CheckChallengeName(fqdn)
	if err != nil {
		return "", err
	}
	if err := CheckKey(value); err != nil {
		return "", err
	}
	return name, nil
}

// zoneIDFor 는 API 가 돌려준 zone 목록에서 이름이 허용 zone 과 정확히 같은 zone 의 id 만 쓴다.
func (c *Client) zoneIDFor(ctx context.Context) (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.zoneID != "" {
		return c.zoneID, nil
	}
	resp, err := c.call(ctx, http.MethodGet, "/zones", nil)
	if err != nil {
		return "", err
	}
	for _, z := range resp.ZoneList {
		if strings.EqualFold(z.ZoneName, AllowedZone) && z.ZoneID != "" {
			c.zoneID = z.ZoneID
			return c.zoneID, nil
		}
	}
	return "", fmt.Errorf("zone 을 찾을 수 없습니다: %s", AllowedZone)
}

// findTXT 는 이름과 타입이 정확히 같은 레코드 세트를 찾는다. 둘 이상이면 사람이 볼 일이라 오류로 둔다.
func (c *Client) findTXT(ctx context.Context, zoneID, name string) (*Recordset, error) {
	path := fmt.Sprintf("/zones/%s/recordsets?limit=%d", url.PathEscape(zoneID), recordsetLimit)
	resp, err := c.call(ctx, http.MethodGet, path, nil)
	if err != nil {
		return nil, err
	}
	var found *Recordset
	for i := range resp.RecordsetList {
		rs := &resp.RecordsetList[i]
		if !strings.EqualFold(rs.RecordsetType, RecordType) || !strings.EqualFold(rs.RecordsetName, name) {
			continue
		}
		if found != nil {
			return nil, fmt.Errorf("%s TXT 레코드 세트가 둘 이상입니다. 콘솔에서 확인하세요", name)
		}
		found = rs
	}
	return found, nil
}

// updateTXT 는 레코드 세트 값을 통째로 바꾼다 (PUT /zones/{zoneId}/recordsets/{recordsetId}, dnsplus-sync.py 의 update 와 같다).
func (c *Client) updateTXT(ctx context.Context, zoneID string, rs *Recordset, records []Record) error {
	if err := c.guardRecordset(rs); err != nil {
		return err
	}
	ttl := rs.RecordsetTTL
	if ttl <= 0 {
		ttl = DefaultTTL
	}
	body := recordsetBody{Recordset: Recordset{RecordsetType: RecordType, RecordsetTTL: ttl, RecordList: records}}
	path := "/zones/" + url.PathEscape(zoneID) + "/recordsets/" + url.PathEscape(rs.RecordsetID)
	_, err := c.call(ctx, http.MethodPut, path, body)
	return err
}

// deleteChallengeRecordset 은 `_acme-challenge.` TXT 레코드 세트 하나만 지운다
// (DELETE /zones/{zoneId}/recordsets?recordsetIdList=<id>, 2026-11-25 실측).
func (c *Client) deleteChallengeRecordset(ctx context.Context, zoneID string, rs *Recordset) error {
	if err := c.guardRecordset(rs); err != nil {
		return err
	}
	path := "/zones/" + url.PathEscape(zoneID) + "/recordsets?recordsetIdList=" + url.QueryEscape(rs.RecordsetID)
	_, err := c.call(ctx, http.MethodDelete, path, nil)
	return err
}

// guardRecordset 은 API 가 돌려준 레코드 세트가 정말 챌린지 TXT 인지 한 번 더 본다 (수정·삭제 직전 마지막 확인).
func (c *Client) guardRecordset(rs *Recordset) error {
	if rs == nil || rs.RecordsetID == "" || strings.ContainsAny(rs.RecordsetID, ",/?&") {
		return fmt.Errorf("%w: 레코드 세트 id 가 올바르지 않습니다", ErrForbidden)
	}
	if !strings.EqualFold(rs.RecordsetType, RecordType) {
		return fmt.Errorf("%w: TXT 가 아닌 레코드 세트는 바꾸지 않습니다", ErrForbidden)
	}
	if _, err := CheckChallengeName(rs.RecordsetName); err != nil {
		return err
	}
	return nil
}

// call 은 요청 하나를 보낸다. 5xx·429·네트워크 오류는 짧게 재시도한다.
// POST 는 서버가 처리했을 수 있어 429 일 때만 재시도한다 (중복 생성 방지).
func (c *Client) call(ctx context.Context, method, path string, body any) (*response, error) {
	var payload []byte
	if body != nil {
		var err error
		if payload, err = json.Marshal(body); err != nil {
			return nil, fmt.Errorf("%s %s: 요청 본문 직렬화 실패: %v", method, path, err)
		}
	}
	wait := c.backoff
	var lastErr error
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		resp, retryable, err := c.once(ctx, method, path, payload)
		if err == nil {
			return resp, nil
		}
		lastErr = err
		if !retryable || attempt == maxAttempts {
			break
		}
		select {
		case <-ctx.Done():
			return nil, fmt.Errorf("%s %s: %v (마지막 오류: %v)", method, path, ctx.Err(), lastErr)
		case <-time.After(wait):
		}
		wait *= 2
	}
	return nil, lastErr
}

func (c *Client) once(ctx context.Context, method, path string, payload []byte) (*response, bool, error) {
	var reader io.Reader
	if payload != nil {
		reader = bytes.NewReader(payload)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.baseURL+"/"+url.PathEscape(c.appkey)+path, reader)
	if err != nil {
		// 요청 생성 오류에는 URL(appkey 포함)이 들어갈 수 있어 원문을 싣지 않는다
		return nil, false, fmt.Errorf("%s %s: 요청을 만들지 못했습니다", method, path)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")

	res, err := c.http.Do(req)
	if err != nil {
		var ue *url.Error
		if errors.As(err, &ue) {
			err = ue.Err // url.Error 는 URL(appkey 포함)을 문자열에 넣는다
		}
		return nil, method != http.MethodPost, errors.New(c.mask(fmt.Sprintf("%s %s: 요청 실패: %v", method, path, err)))
	}
	defer res.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(res.Body, maxResponseBytes))
	if err != nil {
		return nil, method != http.MethodPost, fmt.Errorf("%s %s: 응답을 읽지 못했습니다", method, path)
	}
	if res.StatusCode == http.StatusTooManyRequests {
		return nil, true, fmt.Errorf("%s %s: HTTP %d", method, path, res.StatusCode)
	}
	if res.StatusCode >= 500 {
		return nil, method != http.MethodPost, fmt.Errorf("%s %s: HTTP %d", method, path, res.StatusCode)
	}
	if res.StatusCode >= 300 {
		return nil, false, fmt.Errorf("%s %s: HTTP %d", method, path, res.StatusCode)
	}
	var out response
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, false, fmt.Errorf("%s %s: 응답 JSON 을 해석하지 못했습니다", method, path)
	}
	if !out.Header.IsSuccessful {
		return nil, false, errors.New(c.mask(fmt.Sprintf("%s %s: %d %s", method, path, out.Header.ResultCode, out.Header.ResultMessage)))
	}
	return &out, false, nil
}

// mask 는 문자열에 appkey 가 섞였으면 가린다 (마지막 방어선).
func (c *Client) mask(s string) string {
	s = strings.ReplaceAll(s, c.appkey, mask)
	return strings.ReplaceAll(s, url.PathEscape(c.appkey), mask)
}
