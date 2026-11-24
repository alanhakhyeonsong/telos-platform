terraform {
  required_version = ">= 1.9.0"

  required_providers {
    nhncloud = {
      source  = "nhn-cloud/nhncloud"
      version = "~> 1.0.10"
    }
  }

  # state 는 로컬이고 저장소 밖에 둔다 (ADR 0024, 파일 0600). 경로는 scripts/tf.sh 가
  # terraform init -backend-config=path=$HOME/.telos/nhncloud/terraform/<env>/terraform.tfstate 로 넘긴다.
  # (backend 블록에는 변수·함수를 쓸 수 없어서 경로를 여기에 적지 않는다)
  # state 에는 클러스터 kubeconfig 가 들어가므로 저장소에 복사하지 않는다.
  # IaC 계정으로 바꿀 때 Object Storage(버저닝)로 옮긴다 (ADR 0024 "다시 검토할 조건").
  backend "local" {}
}

# 인증: User Access Key(Opaque) + NKS 프로젝트의 Instance appkey(tenant_id 자리).
# 값은 HCL 에 적지 않는다. profiles/nhncloud/env.sh 가 $HOME/.telos/nhncloud/{uak,instance}.env 를 읽어
# OS_USER_ID / OS_PASSWORD / OS_TENANT_ID 로 export 하고, provider 가 환경변수로 읽는다.
provider "nhncloud" {
  region         = "KR1"
  auth_url       = "https://oauth.api.nhncloudservice.com/iaas-tokens/v3"
  default_domain = "" # 기본값 "default" 가 들어가면 UAK 인증이 실패한다
}
