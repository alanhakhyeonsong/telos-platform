// Telos 표준 앱 파이프라인 (design.md §4.4, ADR 0012·0013). 사용자 Jenkinsfile:
//   @Library('telos') _
//   telosPipeline(type: 'gradle', app: 'sample-app')
// 한 저장소에 앱이 여럿이면(5-5 D3) 앱마다 Jenkinsfile 을 두고 경로를 준다:
//   telosPipeline(type: 'npm', app: 'portal-web', dir: 'frontend')                       // 툴체인 명령·이미지 컨텍스트 = frontend/
//   telosPipeline(type: 'gradle', app: 'portal-api', context: 'portal-app', services: ['postgres'])
//   dir: 툴체인 명령(시험·패키지)을 돌릴 하위 경로 (기본 저장소 루트). context: 이미지 빌드 컨텍스트이자 Dockerfile 위치 (기본 dir).
//   services: 시험 사이드카. postgres 는 TELOS_TEST_POSTGRES_URL 로 시험에 알린다
//   buildMemory: build 컨테이너 메모리 limit (예: '6Gi'). 큰 빌드만, 빌드 네임스페이스 쿼터 안에서
//   alsoPublish: 같은 이미지(같은 digest)를 함께 게시할 같은 테넌트 앱 이름 목록 (예: ['portal-provisioner']). 빌드·서명은 한 번이고
//     publish.sh 가 앱마다 autoDeploy·환경·순서를 따로 검사해 values-image.yaml 들을 한 커밋에 쓴다 (계획 provisioner-in-cluster PI-D7)
//   mirror: true 면 서명·SBOM 을 붙인 digest 를 클러스터 밖 레지스트리(GHCR)로 그대로 복사한다. 플랫폼 테넌트이고 Controller 환경
//     TELOS_MIRROR_TARGETS 에 앱이 있을 때만 된다 (부트스트랩 이미지, 계획 infra-solver-backup-drift S, ADR 0025)
// 단계: Checkout -> Test -> Package -> Image -> Record -> Mirror(mirror: true) -> Publish(app.yaml autoDeploy: true 일 때 커밋)
// 레지스트리 push, 서명·SBOM attestation(OpenBao Transit, cosign 형식), Publish 는 보호 브랜치 빌드만 한다. 판정은 io.telos.Gate (SCM head 기준, ADR 0016). 다른 빌드는 이미지를 만들기만 한다.
// Agent 는 테넌트 빌드 cloud build-<tenant> 에서 뜬다. tenant 는 Job 경로 첫 폴더다.

// 툴체인별 Pod 조각, 테스트·패키지 명령, 테스트 결과 경로 (design.md §3.7.1)
// FORCE_TEST_FAILURE 는 gradle 만 받는다 (샘플 앱의 telos.failTest 속성). 다른 툴체인은 무시한다
// 이미지 빌드 (BuildKit, 멀티 아키텍처). push 여부는 TELOS_PUSH, 레지스트리 자격 증명은 DOCKER_CONFIG(판정 통과 시에만)
@groovy.transform.Field
final String IMAGE_BUILD_SCRIPT = '''
  set -eu
  IMAGE="${REGISTRY_HOST}/${REGISTRY_PROJECT}/${APP}"
  buildctl-daemonless.sh build \\
    --frontend dockerfile.v0 \\
    --local context="${TELOS_CONTEXT}" --local dockerfile="${TELOS_CONTEXT}" \\
    --opt platform=linux/amd64,linux/arm64 \\
    --opt build-arg:TELOS_SOURCE_SHA="${SOURCE_SHA}" \\
    --opt build-arg:TELOS_BUILD_ID="${BUILD_TAG}" \\
    --opt build-arg:TELOS_BUILD_TIME="${BUILD_TIME}" \\
    --output type=image,name="${IMAGE}:${IMAGE_TAG}",push="${TELOS_PUSH}",oci-mediatypes=true \\
    --metadata-file image-metadata.json
'''

@groovy.transform.Field
final Map TOOLCHAINS = [
  // 컨테이너 안에서는 Gradle·Kotlin 이 노드 CPU 수만큼 일꾼을 띄우고 Kotlin 컴파일러 데몬을 따로 띄워 메모리 limit 을 넘는다
  // (portal-api 여러 모듈 빌드가 6Gi 에서도 OOMKilled, 2026-11-24). 일꾼 2개, Kotlin 컴파일은 Gradle 프로세스 안에서
  gradle: [
    pod: 'gradle',
    test: './gradlew --no-daemon --max-workers=2 -Pkotlin.compiler.execution.strategy=in-process test -Ptelos.failTest=${FORCE_TEST_FAILURE}',
    pack: './gradlew --no-daemon --max-workers=2 -Pkotlin.compiler.execution.strategy=in-process bootJar -x test',
    // 여러 모듈 저장소(portal-api)도 모은다. 단일 모듈은 루트 build/ 만 맞는다
    junit: '**/build/test-results/test/*.xml',
    allowEmpty: false,
  ],
  maven: [
    pod: 'maven',
    test: 'test -x ./mvnw || { echo "./mvnw 가 필요하다 (Maven wrapper)"; exit 1; }; ./mvnw -B -ntp -Dmaven.repo.local=/home/jenkins/agent/.m2/repository test',
    pack: './mvnw -B -ntp -Dmaven.repo.local=/home/jenkins/agent/.m2/repository -DskipTests package',
    junit: 'target/surefire-reports/*.xml',
    allowEmpty: false,
  ],
  go: [
    pod: 'go',
    test: 'go test ./...',
    pack: 'go build ./...',
    junit: 'test-results/**/*.xml',
    allowEmpty: true,
  ],
  npm: [
    pod: 'node',
    test: 'npm ci && npm test',
    pack: 'npm run build --if-present',
    junit: 'test-results/**/*.xml',
    allowEmpty: true,
  ],
  pnpm: [
    pod: 'node',
    // Node 25 부터 corepack 이 배포본에 없다. 없으면 npm 으로 사용자 영역에 설치한 뒤 packageManager 버전을 쓴다
    test: 'command -v corepack >/dev/null || { npm install -g --prefix "$HOME/.local" corepack >/dev/null; export PATH="$HOME/.local/bin:$PATH"; }; corepack enable --install-directory "$HOME/.local/bin"; export PATH="$HOME/.local/bin:$PATH"; pnpm install --frozen-lockfile && pnpm test',
    pack: 'export PATH="$HOME/.local/bin:$PATH"; pnpm run --if-present build',
    junit: 'test-results/**/*.xml',
    allowEmpty: true,
  ],
]

// 시험 사이드카: 이름 → Pod 조각과 시험에 넘길 환경 변수
@groovy.transform.Field
final Map SERVICES = [
  postgres: [pod: 'io/telos/pod/services/postgres.yaml', env: ['TELOS_TEST_POSTGRES_URL=jdbc:postgresql://127.0.0.1:5432/postgres', 'TELOS_TEST_POSTGRES_USER=postgres']],
]

// 저장소 안 상대 경로 (. 또는 a/b), .. 금지. 셸·YAML 에 들어가므로 허용 문자만
@groovy.transform.Field
final String RELATIVE_PATH = /\.|[A-Za-z0-9_-][A-Za-z0-9_.-]*(\/[A-Za-z0-9_-][A-Za-z0-9_.-]*)*/

def call(Map cfg = [:]) {
  String type = cfg.type
  String app = cfg.app
  String workDir = cfg.dir ?: '.'
  String context = cfg.context ?: workDir
  List<String> services = (cfg.services ?: []) as List<String>
  String invalid = invalidLayout(workDir, context, services) ?: invalidMemory(cfg.buildMemory as String)
  if (invalid) {
    error "telosPipeline: ${invalid}"
  }
  List<String> serviceEnv = []
  String serviceContainers = ''
  for (String name in services) {          // libraryResource 는 단계라 클로저 밖 반복문에서 부른다 (CPS)
    serviceEnv.addAll(SERVICES[name].env as List<String>)
    serviceContainers += libraryResource(SERVICES[name].pod as String)
  }
  Map tc = TOOLCHAINS[type]
  if (tc == null) {
    error "telosPipeline: type 은 ${TOOLCHAINS.keySet()} 중 하나다 (받음: ${type})"
  }
  if (app == null || !(app ==~ /[a-z0-9]([a-z0-9-]*[a-z0-9])?/)) {
    error "telosPipeline: app 은 소문자·숫자·- 로 쓴다 (받음: ${app})"
  }
  String jobMismatch = appJobMismatch(app, io.telos.Gate.inspect().job as String)
  if (jobMismatch) {
    error "telosPipeline: ${jobMismatch}"
  }
  String invalidAlso = invalidAlsoPublish(app, cfg.alsoPublish)
  if (invalidAlso) {
    error "telosPipeline: ${invalidAlso}"
  }
  if (cfg.mirror != null && !(cfg.mirror instanceof Boolean)) {
    error "telosPipeline: mirror 는 true 또는 false 다 (받음: ${cfg.mirror})"
  }
  boolean mirror = cfg.mirror == true
  // 게시 단계 환경. 함께 게시할 앱이 없으면 넘기지 않는다 (예전 게시와 같게)
  List<String> alsoPublishEnv = cfg.alsoPublish ? ["ALSO_PUBLISH=${(cfg.alsoPublish as List<String>).join(' ')}"] : []
  // 테넌트 = Job 경로 첫 폴더. 폴더마다 자기 cloud 만 허용되어 있다 (design.md §3.15.2)
  List<String> jobPath = env.JOB_NAME.tokenize('/')
  if (jobPath.size() < 2) {
    error "telosPipeline: Job 은 테넌트 폴더 아래 있어야 한다 (JOB_NAME=${env.JOB_NAME})"
  }
  String tenant = jobPath[0]

  // buildMemory: build 컨테이너 메모리 limit (기본은 툴체인 조각 값). 여러 모듈 Gradle 저장소처럼 큰 빌드만 올린다. 빌드 네임스페이스 쿼터 안이어야 한다
  String buildContainer = libraryResource("io/telos/pod/${tc.pod}.yaml")
  if (cfg.buildMemory) {
    String replaced = buildContainer.replaceFirst(/limits: \{ memory: [0-9]+(Mi|Gi) \}/, "limits: { memory: ${cfg.buildMemory} }")
    if (replaced == buildContainer) {
      error 'telosPipeline: build 컨테이너 메모리 limit 을 찾지 못했다 (툴체인 조각 확인)'
    }
    buildContainer = replaced
  }
  String podYaml = libraryResource('io/telos/pod/base.yaml')
    .replace('    # @@BUILD_CONTAINER@@\n', buildContainer)
  podYaml = podYaml.replace('    # @@SERVICE_CONTAINERS@@\n', serviceContainers)
  if (podYaml.contains('@@BUILD_CONTAINER@@') || podYaml.contains('@@SERVICE_CONTAINERS@@') || !podYaml.contains('- name: build')) {
    error 'telosPipeline: Pod 템플릿 조립 실패 (base.yaml 자리표시 확인)'
  }

  pipeline {
    agent {
      kubernetes {
        cloud "build-${tenant}"
        inheritFrom 'default'
        // 기본 템플릿(ci-build toleration, SA 토큰 미마운트)을 버리지 않고 합친다
        yamlMergeStrategy merge()
        defaultContainer 'build'
        yaml podYaml
      }
    }
    parameters {
      booleanParam(name: 'FORCE_TEST_FAILURE', defaultValue: false, description: '검증용: 테스트를 일부러 실패시킨다 (gradle 만, 게시가 일어나지 않아야 한다)')
    }
    options {
      timestamps()
      ansiColor('xterm')
      buildDiscarder(logRotator(numToKeepStr: '30'))
      timeout(time: 30, unit: 'MINUTES')
    }
    environment {
      APP = "${app}"
      TELOS_CONTEXT = "${context}"
    }
    stages {
      stage('Checkout') {
        steps {
          container('jnlp') {          // git 은 jnlp(inbound-agent) 이미지에 있다
            script {
              def scmVars = checkout scm // env.GIT_BRANCH 는 항상 채워지지 않으므로 반환값을 쓴다
              env.SOURCE_SHA = sh(script: 'git rev-parse HEAD', returnStdout: true).trim()
              // 빌드 태그 <branch>-<UTC YYYYMMDDHHmmss>-<sha7> (design.md §4.4.1). 시각은 한 번만 읽는다
              def epoch = sh(script: 'date -u +%s', returnStdout: true).trim()
              env.BUILD_TIME = sh(script: "date -u -d @${epoch} +%Y-%m-%dT%H:%M:%SZ", returnStdout: true).trim()
              def stamp = sh(script: "date -u -d @${epoch} +%Y%m%d%H%M%S", returnStdout: true).trim()
              // 브랜치 정규화: 소문자, [a-z0-9.-] 밖은 -, 연속 - 하나로, 앞뒤 -. 제거, 30자 (ADR 0013, 포털과 같은 규칙)
              withEnv(["SCM_BRANCH=${scmVars.GIT_BRANCH ?: 'unknown'}"]) {
                env.BRANCH_SLUG = sh(script: '''printf '%s' "$SCM_BRANCH" | sed 's#^origin/##' | tr 'A-Z' 'a-z' \
                | sed -E 's/[^a-z0-9.-]+/-/g; s/-+/-/g; s/^[-.]+//; s/[-.]+$//' | cut -c1-30 | sed -E 's/[-.]+$//' ''', returnStdout: true).trim()
              }
              env.IMAGE_TAG = "${env.BRANCH_SLUG}-${stamp}-${env.SOURCE_SHA.take(7)}"
            }
          }
          echo "source sha ${env.SOURCE_SHA}, branch ${env.BRANCH_SLUG}, image tag ${env.IMAGE_TAG}"
          echo io.telos.Gate.describe()
          // 포털 배포 기록이 빌드 시작을 바로 보게 한다 (B2). 실패해도 빌드는 계속한다
          echo "portal event: ${io.telos.PortalEvents.notifyBuild()}"
        }
      }
      stage('Test') {
        steps {
          withEnv(serviceEnv) {
            dir(workDir) {
              sh tc.test
            }
          }
        }
        post {
          always { junit allowEmptyResults: tc.allowEmpty, testResults: (workDir == '.' ? tc.junit : "${workDir}/${tc.junit}") }
        }
      }
      stage('Package') {
        steps {
          dir(workDir) {
            sh tc.pack
          }
        }
      }
      stage('Image') {
        steps {
          container('buildkit') {
            script {
              // push 와 자격 증명은 쓰는 시점에 다시 판정한다 (io.telos.Gate, ADR 0016)
              if (io.telos.Gate.allowed()) {
                Map reg = io.telos.PublishCredentials.registry()
                def ws = getContext(hudson.FilePath)
                String dockerConfigPath = io.telos.PublishCredentials.writeFile(ws, 'docker/config.json', reg.config)
                try {
                  // 값은 Secret 으로만 넘긴다. 환경 변수에는 경로만 둔다 (design.md §3.13.10 E8)
                  wrap([$class: 'MaskPasswordsBuildWrapper', varPasswordPairs: [[password: reg.password], [password: reg.auth]]]) {
                    withEnv(['TELOS_PUSH=true', "DOCKER_CONFIG=${dockerConfigPath.substring(0, dockerConfigPath.lastIndexOf('/'))}"]) {
                      sh IMAGE_BUILD_SCRIPT
                    }
                    // 서명 (design.md §3.8, E7): push 한 digest 를 Controller 가 OpenBao Transit 으로 서명하고 cosign 형식으로 붙인다.
                    // digest 는 방금 BuildKit 이 쓴 메타데이터에서 읽는다 (환경 변수가 아니라)
                    String signDigest = readJSON(file: 'image-metadata.json')['containerimage.digest']
                    String signRepo = io.telos.PublishCredentials.repository(app)
                    Map signed = io.telos.PublishCredentials.sign(signRepo, signDigest)
                    writeFile file: '.telos/sign/payload.json', text: signed.payload
                    writeFile file: '.telos/sign/signature.b64', text: signed.signature
                    writeFile file: '.telos/registry-common.sh', text: libraryResource('io/telos/registry-common.sh')
                    writeFile file: '.telos/cosign-attach.sh', text: libraryResource('io/telos/cosign-attach.sh')
                    container('jnlp') {
                      withEnv(["SIGN_REPO=${signRepo}", "SIGN_DIGEST=${signDigest}", "REGISTRY_AUTH_FILE=${dockerConfigPath}",
                               'REGISTRY_CA_FILE=/home/jenkins/.telos/ca.crt']) {
                        sh 'chmod 0755 .telos/cosign-attach.sh && .telos/cosign-attach.sh "$SIGN_REPO" "$SIGN_DIGEST" .telos/sign/payload.json .telos/sign/signature.b64'
                      }
                    }
                    // SBOM (CycloneDX) 생성과 attestation (design.md §3.8). 같은 digest 를 레지스트리에서 읽는다.
                    // 플랫폼은 linux/amd64 하나로 만든다 (앱 의존성은 아키텍처와 무관, 기반 이미지 차이는 남는다)
                    container('syft') {
                      withEnv(["SIGN_REPO=${signRepo}", "SIGN_DIGEST=${signDigest}",
                               "DOCKER_CONFIG=${dockerConfigPath.substring(0, dockerConfigPath.lastIndexOf('/'))}"]) {
                        sh 'mkdir -p .telos/sbom && /syft scan "registry:${SIGN_REPO}@${SIGN_DIGEST}" --platform linux/amd64 -q -o cyclonedx-json=.telos/sbom/sbom.cdx.json'
                      }
                    }
                    io.telos.PublishCredentials.attestSbom(signRepo, signDigest, ws, '.telos/sbom/sbom.cdx.json', '.telos/sbom/envelope.json')
                    container('jnlp') {
                      withEnv(["SIGN_REPO=${signRepo}", "SIGN_DIGEST=${signDigest}", "REGISTRY_AUTH_FILE=${dockerConfigPath}",
                               'REGISTRY_CA_FILE=/home/jenkins/.telos/ca.crt']) {
                        sh '.telos/cosign-attach.sh --attestation https://cyclonedx.org/bom "$SIGN_REPO" "$SIGN_DIGEST" .telos/sbom/envelope.json'
                      }
                    }
                    archiveArtifacts artifacts: '.telos/sbom/sbom.cdx.json', fingerprint: true
                  }
                } finally {
                  io.telos.PublishCredentials.cleanup(ws)
                }
              } else {
                withEnv(['TELOS_PUSH=false']) {
                  sh IMAGE_BUILD_SCRIPT
                }
              }
            }
          }
        }
      }
      stage('Record') {
        steps {
          script {
            def meta = readJSON file: 'image-metadata.json'
            env.IMAGE_DIGEST = meta['containerimage.digest']
            env.IMAGE_REPO = sh(script: 'echo "${REGISTRY_HOST}/${REGISTRY_PROJECT}/${APP}"', returnStdout: true).trim()
            boolean pushed = io.telos.Gate.allowed()
            writeJSON file: 'image.json', pretty: 2, json: [image: env.IMAGE_REPO, tag: env.IMAGE_TAG, digest: env.IMAGE_DIGEST,
                                                            sourceSha: env.SOURCE_SHA, buildId: env.BUILD_TAG, buildTime: env.BUILD_TIME,
                                                            pushed: pushed, signed: pushed, sbom: pushed ? 'cyclonedx' : null]
            archiveArtifacts artifacts: 'image.json', fingerprint: true
            currentBuild.description = "${env.IMAGE_TAG} -> ${env.IMAGE_DIGEST.take(19)}${pushed ? '' : ' (not pushed)'}"
            echo "TELOS_IMAGE ${env.IMAGE_REPO}:${env.IMAGE_TAG}@${env.IMAGE_DIGEST} SOURCE_SHA ${env.SOURCE_SHA}"
          }
        }
      }
      // 미러 (계획 infra-solver-backup-drift S, ADR 0025). 보호 브랜치 빌드만. 원본은 서명한 저장소(PublishCredentials.repository)와
      // BuildKit 메타데이터의 digest 이고, 대상은 Controller 환경에서만 정한다. 서명·attestation 이 없으면 oci-mirror.sh 가 실패한다
      stage('Mirror') {
        when { expression { mirror && io.telos.Gate.allowed() } }
        steps {
          container('jnlp') {
            script {
              String target = io.telos.PublishCredentials.mirrorTarget(app)
              String source = io.telos.PublishCredentials.repository(app)
              writeFile file: '.telos/registry-common.sh', text: libraryResource('io/telos/registry-common.sh')
              writeFile file: '.telos/oci-mirror.sh', text: libraryResource('io/telos/oci-mirror.sh')
              sh 'chmod 0755 .telos/oci-mirror.sh'
              Map reg = io.telos.PublishCredentials.mirrorRegistry(app)
              def ws = getContext(hudson.FilePath)
              String authFile = io.telos.PublishCredentials.writeFile(ws, 'mirror/config.json', reg.config)
              try {
                wrap([$class: 'MaskPasswordsBuildWrapper', varPasswordPairs: [[password: reg.srcPassword], [password: reg.srcAuth],
                                                                               [password: reg.dstPassword], [password: reg.dstAuth]]]) {
                  // 스크립트 동작을 바꾸는 변수는 여기서 고정한다 (Jenkinsfile 이 바깥 withEnv 로 서명 요구를 끄거나 curl 설정을 바꾸지 못하게)
                  withEnv(["MIRROR_SOURCE=${source}", "MIRROR_TARGET=${target}", "MIRROR_DIGEST=${env.IMAGE_DIGEST}",
                           "MIRROR_TAG=${env.IMAGE_TAG}", "REGISTRY_AUTH_FILE=${authFile}", 'SRC_CA_FILE=/home/jenkins/.telos/ca.crt',
                           'DST_CA_FILE=', 'MIRROR_REQUIRE_SIGNATURE=true', 'REGISTRY_BLOB_MAX_TIME=600', 'REGISTRY_CLEANUP_EXTRA=',
                           'CURL_HOME=/nonexistent']) {
                    sh '.telos/oci-mirror.sh "$MIRROR_SOURCE" "$MIRROR_DIGEST" "$MIRROR_TARGET" "$MIRROR_TAG"'
                  }
                }
              } finally {
                io.telos.PublishCredentials.cleanup(ws)
              }
              writeJSON file: 'mirror.json', pretty: 2, json: [image: target, tag: env.IMAGE_TAG, digest: env.IMAGE_DIGEST,
                                                                source: source, signed: true, sbom: 'cyclonedx']
              archiveArtifacts artifacts: 'mirror.json', fingerprint: true
              currentBuild.description = "${currentBuild.description} | mirror ${target}"
            }
          }
        }
      }
      // 게시 (design.md §4.2-3·4). 보호 브랜치 빌드만 (io.telos.Gate). autoDeploy 판단과 순서 역전 검사는 publish.sh 가 GitOps 저장소를 읽어 한다
      stage('Publish') {
        when { expression { io.telos.Gate.allowed() } }
        steps {
          container('jnlp') {
            script {
              writeFile file: '.telos/publish.sh', text: libraryResource('io/telos/publish.sh')
              writeFile file: '.telos/oci-tag.sh', text: libraryResource('io/telos/oci-tag.sh')
              writeFile file: '.telos/registry-common.sh', text: libraryResource('io/telos/registry-common.sh')
              sh 'chmod 0755 .telos/publish.sh .telos/oci-tag.sh && rm -f deploy.json'
              Map reg = io.telos.PublishCredentials.registry()
              def key = io.telos.PublishCredentials.gitopsKey()
              def ws = getContext(hudson.FilePath)
              String authFile = io.telos.PublishCredentials.writeFile(ws, 'registry/config.json', reg.config)
              String keyFile = io.telos.PublishCredentials.writeFile(ws, 'gitops/id', key)
              try {
                wrap([$class: 'MaskPasswordsBuildWrapper', varPasswordPairs: [[password: reg.password], [password: reg.auth]]]) {
                  withEnv([
                    "IMAGE=${env.IMAGE_REPO}",
                    "DIGEST=${env.IMAGE_DIGEST}",
                    "BUILD_ID_TEXT=${env.BUILD_TAG}",
                    "REGISTRY_AUTH_FILE=${authFile}",
                    'REGISTRY_CA_FILE=/home/jenkins/.telos/ca.crt',
                    "GITOPS_SSH_KEY=${keyFile}",
                    'GITOPS_KNOWN_HOSTS=/home/jenkins/.telos/gitops/known_hosts',
                  ] + alsoPublishEnv) {
                    // GITOPS_REPO, GITOPS_BRANCH, DEPLOY_ENV 는 telos-build-sources 에서 jnlp 환경으로 들어온다
                    sh '.telos/publish.sh'
                  }
                }
              } finally {
                io.telos.PublishCredentials.cleanup(ws)
              }
              if (fileExists('deploy.json')) {
                archiveArtifacts artifacts: 'deploy.json', fingerprint: true
                def deploy = readJSON file: 'deploy.json'
                currentBuild.description = "${currentBuild.description} | ${deploy.deployTag}"
              }
            }
          }
        }
      }
    }
    // 빌드 끝(성공·실패 모두)을 포털에 알린다 (B2). 이 시점의 Jenkins 는 아직 building 이라 결과는 포털 주기 조회·Argo CD 이벤트가 맞춘다.
    // GitOps 반영(Publish)은 이미 끝났으므로 포털이 GITOPS_APPLIED 를 바로 본다
    post {
      always {
        echo "portal event: ${io.telos.PortalEvents.notifyBuild()}"
      }
    }
  }
}

/** dir·context 는 저장소 안 상대 경로, services 는 아는 이름만. 틀리면 사유, 맞으면 null (CPS 밖에서 컬렉션 메서드를 쓴다) */
@NonCPS
String invalidLayout(String workDir, String context, List<String> services) {
  for (Map.Entry<String, String> e in [dir: workDir, context: context].entrySet()) {
    if (!(e.value ==~ RELATIVE_PATH) || e.value.tokenize('/').contains('..')) {
      return "${e.key} 는 저장소 안 상대 경로다 (받음: ${e.value})"
    }
  }
  List<String> unknown = services.findAll { !SERVICES.containsKey(it) }
  return unknown ? "services 는 ${SERVICES.keySet()} 중에서 고른다 (받음: ${unknown})" : null
}

/**
 * alsoPublish 는 비어 있거나 앱 이름(RFC 1123 label, 63자) 목록. 주 앱·중복 금지. 같은 테넌트 GitOps 저장소의 apps/<이름>/app.yaml 이
 * 있는지는 게시 단계(publish.sh)가 저장소를 받은 뒤 확인한다(없으면 실패). 틀리면 사유, 맞으면 null
 */
// Jenkinsfile 의 app 이 이 Job 의 앱(경로 <tenant>/<app>/<branch> 의 두 번째)과 다르면 문구, 같으면 null.
// 다르면 이 Job 이 다른 앱 이름으로 이미지·서명·GitOps values 를 게시한다(2026-11-28 W4: team-prove/prove-connect 가
// telos-prove-app 의 app: 'prove-app' 으로 prove-app 을 게시하고 자기 values-image.yaml 은 생기지 않았다).
// Job 경로는 env.JOB_NAME 이 아니라 Gate.inspect() 의 소유 빌드 job 이다 (withEnv 로 바꿀 수 없다). 경로가 세 단계가
// 아니면(테넌트 폴더 아래 multibranch 가 아니면) 판정하지 않는다: 그런 Job 은 Gate 가 게시를 거부한다.
@NonCPS
String appJobMismatch(String app, String jobFullName) {
  List<String> parts = (jobFullName ?: '').tokenize('/')
  if (parts.size() != 3) {
    return null
  }
  String jobApp = parts[1]
  if (jobApp == app) {
    return null
  }
  return "Jenkinsfile 의 app(${app}) 이 이 Job 의 앱(${parts[0]}/${jobApp})과 다르다. " +
    "이대로면 ${app} 의 이미지와 배포 값에 게시한다. 이 저장소가 ${jobApp} 의 소스면 Jenkinsfile 을 telosPipeline(app: '${jobApp}', ...) 으로 고치고, " +
    "${app} 의 소스라면 ${jobApp} 앱을 이 저장소가 아니라 전용 저장소(또는 같은 저장소의 다른 Jenkinsfile 경로, app.yaml source.jenkinsfile)로 연결한다"
}

@NonCPS
String invalidAlsoPublish(String app, Object value) {
  if (value == null) {
    return null
  }
  if (!(value instanceof List)) {
    return "alsoPublish 는 앱 이름 목록이다 (예: ['portal-provisioner'], 받음: ${value})"
  }
  List<String> names = (value as List).collect { it instanceof CharSequence ? it.toString() : null }
  List bad = names.findAll { it == null || it.length() > 63 || !(it ==~ /[a-z0-9]([a-z0-9-]*[a-z0-9])?/) }
  if (bad) {
    return "alsoPublish 의 앱 이름은 소문자·숫자·- 63자 이내다 (받음: ${bad})"
  }
  if (names.contains(app) || names.unique(false).size() != names.size()) {
    return "alsoPublish 에 주 앱(${app})이나 같은 이름을 두 번 넣지 않는다 (받음: ${names})"
  }
  return null
}

/** buildMemory 는 비어 있거나 1Gi~16Gi 범위의 Mi·Gi 값 (YAML 에 들어가므로 형식만 받는다) */
@NonCPS
String invalidMemory(String value) {
  if (value == null) {
    return null
  }
  def m = value =~ /^([1-9][0-9]{0,5})(Mi|Gi)$/
  if (!m.matches()) {
    return "buildMemory 는 1536Mi, 6Gi 같은 값이다 (받음: ${value})"
  }
  long mi = (m.group(1) as long) * (m.group(2) == 'Gi' ? 1024 : 1)
  return (mi < 1024 || mi > 16384) ? "buildMemory 는 1Gi~16Gi 다 (받음: ${value})" : null
}
