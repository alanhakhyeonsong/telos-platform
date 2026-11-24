// cert-manager ACME DNS-01 webhook 솔버: NHN Cloud DNS Plus (ADR 0025).
//
// 구조는 github.com/cert-manager/webhook-example 을 따른다. 격리 제한(허용 zone 상수,
// `_acme-challenge.` TXT 만)은 internal/dnsplus 패키지가 강제한다.
package main

import (
	"os"

	"github.com/cert-manager/cert-manager/pkg/acme/webhook/cmd"
)

// expectedGroupName 은 ClusterIssuer 의 webhook.groupName 과 APIService 그룹이다.
const expectedGroupName = "acme.telos.io"

func main() {
	groupName := os.Getenv("GROUP_NAME")
	// 프레임워크 관례대로 GROUP_NAME 환경변수를 읽되, 다른 그룹으로 뜨지 않게 값을 고정한다
	if groupName != expectedGroupName {
		os.Stderr.WriteString("GROUP_NAME 환경변수는 " + expectedGroupName + " 이어야 합니다\n")
		os.Exit(1)
	}
	cmd.RunWebhookServer(groupName, newSolver())
}
