package io.telos

import com.cloudbees.groovy.cps.NonCPS
import jenkins.scm.api.SCMHead
import jenkins.scm.api.mixin.ChangeRequestSCMHead
import org.jenkinsci.plugins.workflow.cps.CpsThread

/**
 * 게시 판정 (design.md §3.13.10, ADR 0016).
 *
 * 판정 입력은 사용자 인자·환경 변수가 아니라 현재 CPS 실행의 소유 빌드 → job → SCM head 다.
 * env.BRANCH_NAME 과 빌드 파라미터는 사용자 Jenkinsfile 이 withEnv·대입·properties 로 바꿀 수 있어 쓰지 않는다
 * (2026-11-17 실측, docs/reviews/publish-credential-gate.md A1·A2·A9).
 *
 * 자격 증명을 만들거나 쓰는 함수는 이 판정을 자기 안에서 직접 호출한다. 판정 없이 자격 증명을 만드는
 * 공개 메서드를 이 라이브러리에 두지 않는다 (같은 문서 A3·A4: 사용자 코드가 라이브러리 공개 메서드를 직접 부를 수 있다).
 */
class Gate implements Serializable {
  private static final long serialVersionUID = 1L

  /** 보호 브랜치 목록. 원본은 플랫폼 설정이며, 프로비저너(5-4) 전까지 라이브러리 상수로 둔다 (테넌트가 고칠 수 없는 위치). */
  static final List<String> PROTECTED_BRANCHES = ['main'].asImmutable()

  /** 판정에 쓴 사실값. 로그·기록용이며 판정은 allowed() 로만 한다. */
  @NonCPS
  static Map<String, Object> inspect() {
    def run = CpsThread.current().execution.owner.executable
    def job = run.parent
    SCMHead head = SCMHead.HeadByItem.findHead(job)
    return [
      job          : job.fullName,
      head         : head?.name,
      headType     : head?.getClass()?.simpleName,
      changeRequest: (head instanceof ChangeRequestSCMHead),
    ].asImmutable()
  }

  /** 보호 브랜치 빌드인가. SCM head 가 없는 job(multibranch 가 아닌 job)은 항상 거부한다. */
  @NonCPS
  static boolean allowed() {
    Map<String, Object> i = inspect()
    return i.head != null && !i.changeRequest && PROTECTED_BRANCHES.contains(i.head)
  }

  /** 판정 결과를 한 줄로. 빌드 로그 판독용 (verify 스크립트가 줄 전체 일치로 읽는다). */
  @NonCPS
  static String describe() {
    Map<String, Object> i = inspect()
    return "TELOS_GATE allowed=${allowed()} head=${i.head ?: 'none'} type=${i.headType ?: 'none'} changeRequest=${i.changeRequest}"
  }
}
