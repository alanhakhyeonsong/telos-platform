package io.telos

import com.cloudbees.groovy.cps.NonCPS
import groovy.json.JsonOutput

/**
 * 포털에 빌드 이벤트를 보낸다 (design.md §3.11.3, 계획 portal-observe-mgmt-delivery B2). 포털은 본문의 Job 경로로 그 앱을 다시 조회한다.
 *
 * - Controller(telos-jenkins 네임스페이스)에서 보낸다. 빌드 Pod 는 테넌트 빌드 네임스페이스라 포털 NetworkPolicy 가 받지 않는다.
 * - Job 경로는 실행 중인 빌드에서 읽는다(Gate.inspect). Pipeline 환경 변수(env.JOB_NAME)는 withEnv 로 바뀐다.
 * - 보호 브랜치 빌드만 보낸다. 포털은 배포 브랜치가 아닌 Job 을 무시하고, 토큰 읽기도 게시 판정을 따른다.
 * - 실패해도 빌드를 실패시키지 않는다(이벤트는 지연만 줄인다. 포털 주기 조회가 같은 결과를 낸다). 결과만 돌려준다.
 * - 주소는 Controller 환경 TELOS_PORTAL_HOOK_URL 이다. 없으면 보내지 않는다(포털이 없는 프로필).
 */
class PortalEvents implements Serializable {
  private static final long serialVersionUID = 1L

  static final String URL_ENV = 'TELOS_PORTAL_HOOK_URL'

  /** 보냈으면 HTTP 상태, 보내지 않았으면 사유 */
  @NonCPS
  static String notifyBuild() {
    if (!Gate.allowed()) {
      return 'skipped: 보호 브랜치 빌드가 아니다'
    }
    String base = System.getenv(URL_ENV)
    if (!base) {
      return "skipped: ${URL_ENV} 없음"
    }
    try {
      String job = Gate.inspect().job as String
      HttpURLConnection c = (HttpURLConnection) new URL("${base}/hooks/delivery/ci-engine").openConnection()
      c.requestMethod = 'POST'
      c.connectTimeout = 3000
      c.readTimeout = 5000
      c.doOutput = true
      c.setRequestProperty('Content-Type', 'application/json')
      c.setRequestProperty('Authorization', 'Bearer ' + PublishCredentials.portalHookToken().plainText)
      c.outputStream.withWriter('UTF-8') { it << JsonOutput.toJson([job: job]) }
      return "HTTP ${c.responseCode}"
    } catch (Exception e) {
      // 원문 메시지에 주소·헤더가 섞일 수 있어 예외 클래스만 남긴다
      return "failed: ${e.getClass().name}"
    }
  }
}
