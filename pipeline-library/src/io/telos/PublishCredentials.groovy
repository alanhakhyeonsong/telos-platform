package io.telos

import com.cloudbees.groovy.cps.NonCPS
import groovy.json.JsonOutput
import groovy.json.JsonSlurper
import hudson.FilePath
import hudson.util.Secret

/**
 * 게시 자격 증명 발급 (design.md §3.13.10, ADR 0016).
 *
 * Jenkins Controller 가 자기 ServiceAccount 의 projected 토큰(audience openbao)으로 OpenBao JWT auth 에 로그인해
 * 테넌트 게시 자격 증명을 읽고, 게시 단계 작업 공간에 0600 파일로만 넘긴다.
 *
 * 규칙 (2026-11-17 실측, docs/reviews/publish-credential-gate.md):
 * - 자격 증명에 닿는 모든 공개 메서드는 첫 줄에서 Gate.allowed() 를 확인한다. Groovy 는 private 을 강제하지 않는다.
 * - OpenBao 호출은 vault() 하나를 지나고, 경로는 그 빌드의 테넌트·job 으로 판정한다(authorize). 토큰을 돌려주는 메서드는 없다.
 * - 테넌트·레지스트리 호스트·OpenBao 주소는 사용자가 바꿀 수 없는 곳(실행 중인 빌드의 job 경로, Controller 프로세스 환경)에서 읽는다.
 *   env.JOB_NAME, REGISTRY_HOST 같은 Pipeline 환경 변수는 withEnv 로 바뀐다.
 * - 값은 Secret 객체로만 다룬다. 문자열 step 인자(withEnv, writeFile 등)로 넘기면 빌드 기록에 평문이 남는다.
 */
class PublishCredentials implements Serializable {
  private static final long serialVersionUID = 1L

  static final String TOKEN_FILE = '/var/run/secrets/telos/openbao/token'
  /**
   * JWT auth 마운트 이름은 Management CLUSTER_ID 에 따라 다르다 (local jwt-telos-mgmt, nhncloud jwt-telos-mgmt-kr1).
   * Controller 환경 TELOS_OPENBAO_JWT_MOUNT 에서 읽는다 (사용자 Pipeline 의 withEnv 로 바뀌지 않는다)
   */
  static final String JWT_MOUNT_ENV = 'TELOS_OPENBAO_JWT_MOUNT'
  static final String ROLE = 'jenkins-controller'
  /**
   * 자격 증명 디렉토리 이름 접두사. 작업 공간(= 이미지 빌드 컨텍스트) 밖, 같은 공유 볼륨의 형제 디렉토리에 둔다.
   * 작업 공간 안에 두면 Dockerfile 의 COPY . . 이 자격 증명을 이미지에 넣는다
   */
  static final String DIR_PREFIX = '.telos-secret-'

  /** 판정을 통과한 빌드의 테넌트. job 경로 첫 폴더 (design.md §3.15.2) */
  @NonCPS
  static String tenant() {
    requireAllowed()
    String job = Gate.inspect().job as String
    List<String> parts = job.tokenize('/')
    if (parts.size() < 2) {
      throw new IllegalStateException("게시 자격 증명: Job 은 테넌트 폴더 아래 있어야 한다 (${job})")
    }
    return parts[0]
  }

  /** 레지스트리 docker config(JSON) 와 마스킹 대상. registry 호스트는 Controller 환경 TELOS_REGISTRY_HOST */
  @NonCPS
  static Map<String, Secret> registry() {
    requireAllowed()
    Map<String, String> kv = read("tenants/${tenant()}/container-registry/ci-push")
    String host = requiredEnv('TELOS_REGISTRY_HOST')
    String auth = "${kv.username}:${kv.password}".bytes.encodeBase64().toString()
    String config = JsonOutput.toJson([auths: [(host): [auth: auth]]])
    return [config: Secret.fromString(config), password: Secret.fromString(kv.password), auth: Secret.fromString(auth)]
  }

  /** 테넌트 GitOps 저장소 쓰기 키 (OpenSSH 형식, 끝 줄바꿈 포함) */
  @NonCPS
  static Secret gitopsKey() {
    requireAllowed()
    String key = read("tenants/${tenant()}/gitops-repository/ci").get('ssh-privatekey')
    return Secret.fromString(key.endsWith('\n') ? key : key + '\n')
  }

  /**
   * 포털 빌드 이벤트 수신 토큰 (kv platform/portal/webhook/ci-engine, 계획 portal-observe-mgmt-delivery B2).
   * 보호 브랜치 빌드만 읽는다. 값은 PortalEvents 가 Controller 에서 HTTP 헤더로만 쓰고 빌드 기록에 남기지 않는다
   */
  @NonCPS
  static Secret portalHookToken() {
    requireAllowed()
    return Secret.fromString(read('platform/portal/webhook/ci-engine').token)
  }

  /**
   * 미러 (계획 infra-solver-backup-drift S, ADR 0025). 부트스트랩이 신뢰 레지스트리보다 먼저 받아야 하는 플랫폼 이미지(DNS-01 솔버)를
   * 서명·SBOM 째 클러스터 밖 레지스트리(GHCR)로 복사한다. 쓸 수 있는 곳은 아래 셋이 모두 맞을 때뿐이다.
   * - 보호 브랜치 빌드 (Gate)
   * - 플랫폼 테넌트 빌드 (job 경로 첫 폴더). 사용자 테넌트는 플랫폼 GHCR 토큰을 쓸 수 없다
   * - Controller 환경 TELOS_MIRROR_TARGETS 에 그 앱이 있다 ("<app>=ghcr.io/<owner>/<repository>" 를 쉼표로, telos-gitops Jenkins values)
   * 대상 저장소는 Jenkinsfile 인자가 아니라 이 환경에서만 정한다
   */
  static final String MIRROR_TARGETS_ENV = 'TELOS_MIRROR_TARGETS'
  static final String MIRROR_TENANT = 'platform'
  static final String MIRROR_KV = 'platform/container-registry/ghcr-mirror'
  static final String MIRROR_HOST = 'ghcr.io'

  /**
   * 미러 대상 저장소 (ghcr.io/<owner>/<repository>). 앱 이름은 인자가 아니라 이 빌드의 job 경로(<테넌트>/<앱>/<브랜치>)와 같아야 한다.
   * 같은 테넌트의 다른 Job(예: platform/portal-api)이 솔버 앱 이름을 넘겨 GHCR 토큰을 받지 못하게 한다
   */
  @NonCPS
  static String mirrorTarget(String app) {
    requireAllowed()
    String jobApp = mirrorJobApp()
    if (jobApp != app) {
      throw new SecurityException("미러: 이 빌드(${Gate.inspect().job})는 ${app} 를 미러할 수 없다")
    }
    return mirrorTargets()[app]
  }

  /** 미러를 쓸 수 있는 빌드면 그 앱 이름, 아니면 SecurityException (플랫폼 테넌트이고 job 의 앱이 TELOS_MIRROR_TARGETS 에 있다) */
  @NonCPS
  private static String mirrorJobApp() {
    String t = tenant()
    if (t != MIRROR_TENANT) {
      throw new SecurityException("미러: 플랫폼 테넌트 빌드만 쓸 수 있다 (테넌트 ${t})")
    }
    String app = (Gate.inspect().job as String).tokenize('/')[1]
    if (!mirrorTargets().containsKey(app)) {
      throw new SecurityException("미러: ${t}/${app} 는 Controller 환경 ${MIRROR_TARGETS_ENV} 에 없다 (telos-gitops Jenkins values)")
    }
    return app
  }

  /** Controller 환경 TELOS_MIRROR_TARGETS 해석. 형식이 틀리거나 같은 앱이 두 번 있으면 실패한다 */
  @NonCPS
  private static Map<String, String> mirrorTargets() {
    Map<String, String> targets = [:]
    for (String entry : (System.getenv(MIRROR_TARGETS_ENV) ?: '').split(',')) {
      String e = entry.trim()
      if (e) {
        int i = e.indexOf('=')
        if (i <= 0) {
          throw new IllegalStateException("${MIRROR_TARGETS_ENV} 형식 오류 (<app>=<저장소>)")
        }
        String app = e.substring(0, i)
        String target = e.substring(i + 1)
        if (targets.containsKey(app)) {
          throw new IllegalStateException("${MIRROR_TARGETS_ENV} 에 ${app} 가 두 번 있다")
        }
        if (!(target ==~ /${java.util.regex.Pattern.quote(MIRROR_HOST)}\/[a-z0-9]([a-z0-9._-]*[a-z0-9])?\/[a-z0-9]([a-z0-9._-]*[a-z0-9])?/)) {
          throw new IllegalStateException("미러: 대상 ${target} 은 ${MIRROR_HOST}/<owner>/<repository> 가 아니다")
        }
        targets[app] = target
      }
    }
    return targets
  }

  /**
   * 미러 단계 docker config: 원본(신뢰 레지스트리, 테넌트 ci-push)과 대상(GHCR, kv platform/container-registry/ghcr-mirror) 두 호스트.
   * GHCR 토큰은 write:packages 만 가진 플랫폼 운영자 토큰이다. 값은 Secret 으로만 돌려준다
   */
  @NonCPS
  static Map<String, Secret> mirrorRegistry(String app) {
    mirrorTarget(app)
    Map<String, String> src = read("tenants/${tenant()}/container-registry/ci-push")
    Map<String, String> dst = read(MIRROR_KV)
    if (!dst.username || !dst.password) {
      throw new IllegalStateException("미러: kv/${MIRROR_KV} 에 username·password 가 없다 (make configure, ghcr-mirror.env)")
    }
    String host = requiredEnv('TELOS_REGISTRY_HOST')
    String srcAuth = "${src.username}:${src.password}".bytes.encodeBase64().toString()
    String dstAuth = "${dst.username}:${dst.password}".bytes.encodeBase64().toString()
    String config = JsonOutput.toJson([auths: [(host): [auth: srcAuth], (MIRROR_HOST): [auth: dstAuth]]])
    return [config: Secret.fromString(config),
            srcPassword: Secret.fromString(src.password), srcAuth: Secret.fromString(srcAuth),
            dstPassword: Secret.fromString(dst.password), dstAuth: Secret.fromString(dstAuth)]
  }

  /** 서명·게시 대상 저장소 <신뢰 레지스트리>/<테넌트>/<app>. app 은 telosPipeline 이 검증한 이름 */
  @NonCPS
  static String repository(String app) {
    requireAllowed()
    if (!(app ==~ /[a-z0-9]([a-z0-9-]*[a-z0-9])?/)) {
      throw new IllegalArgumentException("app 이름 형식 오류 (${app})")
    }
    return "${requiredEnv('TELOS_REGISTRY_HOST')}/${tenant()}/${app}"
  }

  /**
   * 이미지 digest 서명 (design.md §3.8, §3.13.10 E7). 서명은 OpenBao Transit 키 cosign-<tenant> 로 하고 개인키는 OpenBao 밖으로 나가지 않는다.
   * 서명 대상 저장소는 신뢰 레지스트리의 그 테넌트 프로젝트 아래여야 한다. 이 검사는 페이로드 형식을 위한 것이고, 격리의 근거는
   * 키다: 빌드는 자기 테넌트 키(cosign-<tenant>)로만 서명할 수 있고(authorize), 각 테넌트 검증 정책은 그 테넌트 공개키만 믿는다.
   * 돌려주는 값(cosign simplesigning 페이로드, base64 서명)은 공개 정보다. 붙이는 일은 cosign-attach.sh 가 한다
   */
  @NonCPS
  static Map<String, String> sign(String repository, String digest) {
    requireAllowed()
    String t = tenant()
    String host = requiredEnv('TELOS_REGISTRY_HOST')
    if (!(digest ==~ /sha256:[0-9a-f]{64}/)) {
      throw new IllegalArgumentException("서명: digest 형식 오류 (${digest})")
    }
    if (!(repository ==~ /${java.util.regex.Pattern.quote(host + '/' + t + '/')}[a-z0-9]([a-z0-9._-]*[a-z0-9])?/)) {
      throw new SecurityException("서명: 저장소 ${repository} 는 ${host}/${t}/ 아래가 아니다")
    }
    String payload = JsonOutput.toJson([
      critical: [identity: ['docker-reference': repository], image: ['docker-manifest-digest': digest],
                 type: 'cosign container image signature'],
      optional: null,
    ])
    def res = vault('POST', "transit/sign/cosign-${t}/sha2-256", JsonOutput.toJson([input: payload.bytes.encodeBase64().toString()]))
    if (res.code != 200) {
      throw new IllegalStateException("OpenBao 서명 실패 (HTTP ${res.code})")
    }
    String sig = new JsonSlurper().parseText(res.body).data.signature as String
    return [payload: payload, signature: sig.replaceFirst(/^vault:v\d+:/, '')]
  }

  static final String SBOM_PREDICATE = 'https://cyclonedx.org/bom'

  /**
   * CycloneDX SBOM attestation (design.md §3.8). in-toto Statement 를 만들고 DSSE PAE 를 Transit(cosign-<tenant>)으로 서명해
   * DSSE 봉투를 작업 공간 파일로 쓴다. SBOM 은 크므로 CPS 변수에 담지 않고 이 메서드 안에서만 읽는다. 결과는 공개 정보다
   */
  @NonCPS
  static void attestSbom(String repository, String digest, FilePath ws, String sbomRel, String envelopeRel) {
    requireAllowed()
    String t = tenant()
    String host = requiredEnv('TELOS_REGISTRY_HOST')
    if (!(digest ==~ /sha256:[0-9a-f]{64}/)) {
      throw new IllegalArgumentException("SBOM: digest 형식 오류 (${digest})")
    }
    if (!(repository ==~ /${java.util.regex.Pattern.quote(host + '/' + t + '/')}[a-z0-9]([a-z0-9._-]*[a-z0-9])?/)) {
      throw new SecurityException("SBOM: 저장소 ${repository} 는 ${host}/${t}/ 아래가 아니다")
    }
    String sbom = ws.child(sbomRel).readToString().trim()
    def parsed = new JsonSlurper().parseText(sbom)
    if (!(parsed instanceof Map) || parsed.bomFormat != 'CycloneDX') {
      throw new IllegalStateException('SBOM: CycloneDX JSON 이 아니다')
    }
    // SBOM 원문을 그대로 predicate 에 넣는다 (다시 직렬화하지 않는다)
    String head = JsonOutput.toJson([_type: 'https://in-toto.io/Statement/v0.1', predicateType: SBOM_PREDICATE,
                                     subject: [[name: repository, digest: [sha256: digest.substring(7)]]]])
    String statement = head.substring(0, head.length() - 1) + ',"predicate":' + sbom + '}'
    byte[] payload = statement.getBytes('UTF-8')
    String payloadType = 'application/vnd.in-toto+json'
    // DSSE PAE: "DSSEv1 <len(type)> <type> <len(payload)> <payload>" (길이는 바이트 수)
    ByteArrayOutputStream paeOut = new ByteArrayOutputStream()
    paeOut.write("DSSEv1 ${payloadType.getBytes('UTF-8').length} ${payloadType} ${payload.length} ".getBytes('UTF-8'))
    paeOut.write(payload)
    byte[] pae = paeOut.toByteArray()
    def res = vault('POST', "transit/sign/cosign-${t}/sha2-256", JsonOutput.toJson([input: pae.encodeBase64().toString()]))
    if (res.code != 200) {
      throw new IllegalStateException("OpenBao SBOM 서명 실패 (HTTP ${res.code})")
    }
    String sig = (new JsonSlurper().parseText(res.body).data.signature as String).replaceFirst(/^vault:v\d+:/, '')
    String envelope = JsonOutput.toJson([payloadType: payloadType, payload: payload.encodeBase64().toString(),
                                         signatures: [[keyid: '', sig: sig]]])
    ws.child(envelopeRel).write(envelope, 'UTF-8')
  }

  /** 자격 증명 디렉토리 (작업 공간의 형제). Agent Pod 의 모든 컨테이너가 같은 볼륨으로 본다 */
  @NonCPS
  static FilePath secretDir(FilePath ws) {
    return ws.getParent().child(DIR_PREFIX + ws.getName())
  }

  /** 자격 증명 디렉토리에 0600 파일로 쓰고 절대 경로를 돌려준다. 이름은 그 디렉토리 안 상대 경로만 */
  @NonCPS
  static String writeFile(FilePath ws, String name, Secret value) {
    requireAllowed()
    if (!(name ==~ /[A-Za-z0-9_.-]+(\/[A-Za-z0-9_.-]+)*/) || name.tokenize('/').contains('..')) {
      throw new IllegalArgumentException("자격 증명 파일 이름 형식 오류 (${name})")
    }
    FilePath f = secretDir(ws).child(name)
    f.getParent().mkdirs()
    f.write(value.plainText, 'UTF-8')
    f.chmod(0600)
    return f.remote
  }

  /** 자격 증명 디렉토리 삭제. 판정과 무관하게 호출할 수 있다 (finally) */
  @NonCPS
  static void cleanup(FilePath ws) {
    secretDir(ws).deleteRecursive()
  }

  // ---------------------------------------------------------------- OpenBao
  // Groovy 는 private 을 강제하지 않고 trusted 라이브러리 메서드는 샌드박스 사용자 코드에서 그대로 불린다
  // (reviews/publish-credential-gate.md A3·A4). 그래서 OpenBao 호출은 모두 vault() 하나를 지나고, vault() 가 경로를 이 빌드의
  // 테넌트·job 기준으로 판정한다(authorize). OpenBao 토큰을 돌려주는 메서드는 두지 않는다. 사용자 Jenkinsfile 이 read·vault 를
  // 직접 불러도 다른 테넌트 경로와 플랫폼 미러 토큰에는 닿지 못한다 (2026-11-28 코드 리뷰 지적, 계획 infra-solver-backup-drift)

  @NonCPS
  private static Map<String, String> read(String path) {
    def res = vault('GET', "kv/data/${path}", null)
    if (res.code != 200) {
      throw new IllegalStateException("OpenBao kv/${path} 읽기 실패 (HTTP ${res.code})")
    }
    return (new JsonSlurper().parseText(res.body).data.data as Map<String, String>)
  }

  /** 로그인 → 요청 → 토큰 폐기. 경로는 authorize 를 통과해야 한다. 응답(code, body)만 돌려준다 */
  @NonCPS
  private static Map vault(String method, String path, String body) {
    requireAllowed()
    authorize(method, path)
    String addr = requiredEnv('TELOS_OPENBAO_ADDR')
    String mount = requiredEnv(JWT_MOUNT_ENV)
    if (!(mount ==~ /jwt-telos-[a-z0-9]([a-z0-9-]*[a-z0-9])?/)) {
      throw new IllegalStateException("${JWT_MOUNT_ENV} 형식 오류 (${mount})")
    }
    String jwt = new File(TOKEN_FILE).text.trim()
    def login = http('POST', "${addr}/v1/auth/${mount}/login", null, JsonOutput.toJson([role: ROLE, jwt: jwt]))
    if (login.code != 200) {
      throw new IllegalStateException("OpenBao 로그인 실패 (auth/${mount}, HTTP ${login.code})")
    }
    String token = new JsonSlurper().parseText(login.body).auth.client_token as String
    try {
      return http(method, "${addr}/v1/${path}", token, body)
    } finally {
      http('POST', "${addr}/v1/auth/token/revoke-self", token, '{}')
    }
  }

  /**
   * 이 빌드가 부를 수 있는 OpenBao 경로. 테넌트는 job 경로 첫 폴더다(Gate.inspect, 사용자가 바꿀 수 없다).
   * - 자기 테넌트의 게시 자격 증명(ci-push, gitops ci)과 자기 서명 키
   * - 포털 빌드 이벤트 토큰 (모든 테넌트 빌드가 쓰는 공유 토큰, PortalEvents)
   * - GHCR 미러 토큰은 미러가 허용된 플랫폼 Job 만 (mirrorJobApp)
   */
  @NonCPS
  private static void authorize(String method, String path) {
    String t = tenant()
    List<String> allowed = [
      "GET kv/data/tenants/${t}/container-registry/ci-push".toString(),
      "GET kv/data/tenants/${t}/gitops-repository/ci".toString(),
      "POST transit/sign/cosign-${t}/sha2-256".toString(),
      'GET kv/data/platform/portal/webhook/ci-engine',
    ]
    String request = "${method} ${path}".toString()
    if (request == "GET kv/data/${MIRROR_KV}".toString()) {
      mirrorJobApp()   // 허용되지 않으면 SecurityException
      return
    }
    if (!allowed.contains(request)) {
      throw new SecurityException("OpenBao: 테넌트 ${t} 빌드는 ${request} 를 쓸 수 없다")
    }
  }

  /**
   * OpenBao 로만, vault() 가 쓰는 경로로만 보낸다. 사용자 코드가 이 메서드를 직접 불러 Controller 네트워크 위치에서
   * 다른 주소나 인증 없는 OpenBao 엔드포인트(sys/generate-root, sys/rekey 등)를 부르지 못하게 한다 (2026-11-28 리뷰 A-1)
   */
  @NonCPS
  private static Map http(String method, String url, String token, String body) {
    requireAllowed()
    String base = requiredEnv('TELOS_OPENBAO_ADDR') + '/v1/'
    if (!url.startsWith(base)) {
      throw new SecurityException('OpenBao 주소가 아닌 곳으로 보낼 수 없다')
    }
    String path = url.substring(base.length())
    if (!(method == 'POST' && path == "auth/${requiredEnv(JWT_MOUNT_ENV)}/login".toString())
        && !(method == 'POST' && path == 'auth/token/revoke-self')) {
      authorize(method, path)
    }
    HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection()
    c.requestMethod = method
    c.connectTimeout = 5000
    c.readTimeout = 10000
    if (token) { c.setRequestProperty('X-Vault-Token', token) }
    if (body != null) {
      c.doOutput = true
      c.setRequestProperty('Content-Type', 'application/json')
      c.outputStream.withWriter('UTF-8') { it << body }
    }
    int code = c.responseCode
    String text = code < 400 ? c.inputStream.getText('UTF-8') : (c.errorStream?.getText('UTF-8') ?: '')
    return [code: code, body: text]
  }

  @NonCPS
  private static String requiredEnv(String name) {
    String v = System.getenv(name)
    if (!v) { throw new IllegalStateException("Controller 환경 변수 ${name} 이 없다 (telos-gitops Jenkins values)") }
    return v
  }

  @NonCPS
  private static void requireAllowed() {
    if (!Gate.allowed()) {
      throw new SecurityException('게시 자격 증명: 보호 브랜치 빌드가 아니다 (' + Gate.describe() + ')')
    }
  }
}
