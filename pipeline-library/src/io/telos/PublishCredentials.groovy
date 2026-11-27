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
   * 서명 대상 저장소는 신뢰 레지스트리의 그 테넌트 프로젝트 아래여야 한다 (다른 테넌트 이미지에 서명하지 못한다).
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
    String addr = requiredEnv('TELOS_OPENBAO_ADDR')
    String token = login(addr)
    try {
      def res = http('POST', "${addr}/v1/transit/sign/cosign-${t}/sha2-256", token,
        JsonOutput.toJson([input: payload.bytes.encodeBase64().toString()]))
      if (res.code != 200) {
        throw new IllegalStateException("OpenBao 서명 실패 (HTTP ${res.code})")
      }
      String sig = new JsonSlurper().parseText(res.body).data.signature as String
      return [payload: payload, signature: sig.replaceFirst(/^vault:v\d+:/, '')]
    } finally {
      http('POST', "${addr}/v1/auth/token/revoke-self", token, '{}')
    }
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
    String addr = requiredEnv('TELOS_OPENBAO_ADDR')
    String token = login(addr)
    String sig
    try {
      def res = http('POST', "${addr}/v1/transit/sign/cosign-${t}/sha2-256", token,
        JsonOutput.toJson([input: pae.encodeBase64().toString()]))
      if (res.code != 200) {
        throw new IllegalStateException("OpenBao SBOM 서명 실패 (HTTP ${res.code})")
      }
      sig = (new JsonSlurper().parseText(res.body).data.signature as String).replaceFirst(/^vault:v\d+:/, '')
    } finally {
      http('POST', "${addr}/v1/auth/token/revoke-self", token, '{}')
    }
    String envelope = JsonOutput.toJson([payloadType: payloadType, payload: payload.encodeBase64().toString(),
                                         signatures: [[keyid: '', sig: sig]]])
    ws.child(envelopeRel).write(envelope, 'UTF-8')
  }

  /** 자격 증명 디렉토리 (작업 공간의 형제). Agent Pod 의 모든 컨테이너가 같은 볼륨으로 본다 */
  @NonCPS
  static FilePath secretDir(FilePath ws) {
    return ws.getParent().child(DIR_PREFIX + ws.getName())
  }

  /** 자격 증명 디렉토리에 0600 파일로 쓰고 절대 경로를 돌려준다 */
  @NonCPS
  static String writeFile(FilePath ws, String name, Secret value) {
    requireAllowed()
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

  @NonCPS
  private static Map<String, String> read(String path) {
    requireAllowed()
    String addr = requiredEnv('TELOS_OPENBAO_ADDR')
    String token = login(addr)
    try {
      def res = http('GET', "${addr}/v1/kv/data/${path}", token, null)
      if (res.code != 200) {
        throw new IllegalStateException("OpenBao kv/${path} 읽기 실패 (HTTP ${res.code})")
      }
      return (new JsonSlurper().parseText(res.body).data.data as Map<String, String>)
    } finally {
      http('POST', "${addr}/v1/auth/token/revoke-self", token, '{}')
    }
  }

  @NonCPS
  private static String login(String addr) {
    requireAllowed()
    String jwt = new File(TOKEN_FILE).text.trim()
    String mount = requiredEnv(JWT_MOUNT_ENV)
    if (!(mount ==~ /jwt-telos-[a-z0-9]([a-z0-9-]*[a-z0-9])?/)) {
      throw new IllegalStateException("${JWT_MOUNT_ENV} 형식 오류 (${mount})")
    }
    def res = http('POST', "${addr}/v1/auth/${mount}/login", null, JsonOutput.toJson([role: ROLE, jwt: jwt]))
    if (res.code != 200) {
      throw new IllegalStateException("OpenBao 로그인 실패 (auth/${mount}, HTTP ${res.code})")
    }
    return new JsonSlurper().parseText(res.body).auth.client_token as String
  }

  @NonCPS
  private static Map http(String method, String url, String token, String body) {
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
