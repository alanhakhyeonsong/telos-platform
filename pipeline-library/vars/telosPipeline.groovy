// Telos 표준 앱 파이프라인 (design.md §4.4, ADR 0012·0013). 사용자 Jenkinsfile:
//   @Library('telos') _
//   telosPipeline(type: 'gradle', app: 'sample-app')
// 단계: Checkout -> Test -> Package -> Image -> Record -> Publish(app.yaml autoDeploy: true 일 때 커밋)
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
    --local context=. --local dockerfile=. \\
    --opt platform=linux/amd64,linux/arm64 \\
    --opt build-arg:TELOS_SOURCE_SHA="${SOURCE_SHA}" \\
    --opt build-arg:TELOS_BUILD_ID="${BUILD_TAG}" \\
    --opt build-arg:TELOS_BUILD_TIME="${BUILD_TIME}" \\
    --output type=image,name="${IMAGE}:${IMAGE_TAG}",push="${TELOS_PUSH}",oci-mediatypes=true \\
    --metadata-file image-metadata.json
'''

@groovy.transform.Field
final Map TOOLCHAINS = [
  gradle: [
    pod: 'gradle',
    test: './gradlew --no-daemon test -Ptelos.failTest=${FORCE_TEST_FAILURE}',
    pack: './gradlew --no-daemon bootJar -x test',
    junit: 'build/test-results/test/*.xml',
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

def call(Map cfg = [:]) {
  String type = cfg.type
  String app = cfg.app
  Map tc = TOOLCHAINS[type]
  if (tc == null) {
    error "telosPipeline: type 은 ${TOOLCHAINS.keySet()} 중 하나다 (받음: ${type})"
  }
  if (app == null || !(app ==~ /[a-z0-9]([a-z0-9-]*[a-z0-9])?/)) {
    error "telosPipeline: app 은 소문자·숫자·- 로 쓴다 (받음: ${app})"
  }
  // 테넌트 = Job 경로 첫 폴더. 폴더마다 자기 cloud 만 허용되어 있다 (design.md §3.15.2)
  List<String> jobPath = env.JOB_NAME.tokenize('/')
  if (jobPath.size() < 2) {
    error "telosPipeline: Job 은 테넌트 폴더 아래 있어야 한다 (JOB_NAME=${env.JOB_NAME})"
  }
  String tenant = jobPath[0]

  String podYaml = libraryResource('io/telos/pod/base.yaml')
    .replace('    # @@BUILD_CONTAINER@@\n', libraryResource("io/telos/pod/${tc.pod}.yaml"))
  if (podYaml.contains('@@BUILD_CONTAINER@@') || !podYaml.contains('- name: build')) {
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
        }
      }
      stage('Test') {
        steps {
          sh tc.test
        }
        post {
          always { junit allowEmptyResults: tc.allowEmpty, testResults: tc.junit }
        }
      }
      stage('Package') {
        steps {
          sh tc.pack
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
                  ]) {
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
  }
}
