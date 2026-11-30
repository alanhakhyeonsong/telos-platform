---
title: 역할별 할 수 있는 일
sidebar_position: 6
description: viewer, developer, release-manager, team-admin 이 포털에서 할 수 있는 일과 같은 화면을 역할마다 본 모습
---

# 역할별 할 수 있는 일

**필요 역할**: 모두

역할은 viewer → developer → release-manager → team-admin 순으로 위 역할의 권한을 모두 포함합니다. 역할을 바꾸려면 팀 관리자에게 요청합니다([팀 관리](./team.md#구성원)). 권한 판단 방식은 [권한 모델](../architecture/access-model.md)에 있습니다.

## 역할 비교표

정책에 정의된 액션 기준입니다. 표의 액션 이름은 버튼 툴팁에 나오는 이름과 같습니다.

| 할 일 | 액션 | viewer | developer | release-manager | team-admin |
|---|---|:-:|:-:|:-:|:-:|
| 앱·빌드·이미지·배포 기록·런타임 상태·구성원 보기 | `*:Read` | O | O | O | O |
| 지표·알림, 배포 전후 비교 보기 | `observe:ReadMetrics` | O | O | O | O |
| 로그·트레이스 보기 (관측 탭) | `observe:*` | | O | O | O |
| Pod 로그 보기 (런타임 탭) | `runtime:ReadLogs` | | O | O | O |
| 빌드 실행·중단 | `build:Run`, `build:Cancel` | | O | O | O |
| Alpha·Beta 롤백 | `deploy:Rollback` | | O | O | O |
| Alpha 배포 전략 바꾸기 | `app:Configure` | | O | O | O |
| 점진 배포 전환·다음 단계·끝까지 진행 (Alpha·Beta) | `deploy:Advance` | | O | O | O |
| 점진 배포 중단 (모든 환경) | `deploy:Abort` | | O | O | O |
| 다음 환경으로 승격 | `deploy:Promote` | | | O | O |
| Prod 롤백 | `deploy:Rollback` | | | O | O |
| Prod 점진 배포 전환·다음 단계·끝까지 진행 | `deploy:Advance` | | | O | O |
| Beta·Prod 배포 전략 바꾸기 (PR 생성까지) | `app:Configure` | | | O | O |
| 저장소 연결 | `repo:Connect` | | | | O |
| 구성원 역할 바인딩 변경 | `iam:ManageBinding` | | | | O |

- Beta·Prod 는 설계상 환경 이름입니다. 지금 검증 환경은 Alpha 하나라 승격, Prod 롤백, Beta·Prod 배포 전략 변경은 화면에서 확인할 수 없습니다.
- 배포 전략과 점진 배포 버튼은 [배포 전략: 블루그린·카나리](./progressive.md)에 있습니다.
- 구성원 역할 변경은 포털 버튼이 아니라 PR 로 합니다([팀 관리](./team.md#구성원)).

## 화면에서 확인한 차이

2026-11-27 같은 앱(`team-prove` 팀의 `prove-app`, Alpha 환경)을 역할별 계정으로 열어 본 결과입니다.

| 화면 | viewer | developer | release-manager | team-admin |
|---|---|---|---|---|
| 왼쪽 메뉴 | 앱, 구성원 | 앱, 구성원 | 앱, 구성원 | 앱, **저장소 연결**, 구성원 |
| 앱 목록 **저장소 연결** 버튼 | 없음 | 없음 | 없음 | 있음 |
| 앱 상세 탭 | 다섯 탭 모두 | 다섯 탭 모두 | 다섯 탭 모두 | 다섯 탭 모두 |
| 빌드 실행 | 비활성 (`build:Run` 권한 요청 안내) | 활성 | 활성 | 활성 |
| 롤백 버튼 | 비활성 (`deploy:Rollback` 권한 요청 안내) | 비활성 (되돌릴 이전 정상 버전 없음) | 같음 | 같음 |
| 런타임 Pod 로그 | 비활성 (`runtime:ReadLogs` 권한 요청 안내) | 열림 | 열림 | 열림 |
| 관측 지표·알림 | 보임 | 보임 | 보임 | 보임 |
| 관측 트레이스·로그 | "권한이 없어요" | 보임 | 보임 | 보임 |

롤백 버튼은 developer 이상에서도 비활성이었지만 이유가 다릅니다. viewer 는 **권한** 때문이고, developer 이상은 이 앱에 되돌릴 이전 정상 배포가 없다는 **상태** 때문입니다. 이전 배포가 있는 다른 앱에서는 developer 계정으로 롤백 확인 창까지 열리는 것을 확인했습니다([빌드·배포·롤백](./delivery.md#롤백)).

## 같은 화면, 역할별 모습

### 앱 목록

viewer·developer·release-manager 는 같은 화면을 봅니다. team-admin 에게는 메뉴와 오른쪽 위에 **저장소 연결**이 더 보입니다.

![앱 목록: viewer](/img/portal/app-list-viewer.png)

![앱 목록: team-admin](/img/portal/app-list-team-admin.png)

### 배포 탭 롤백 버튼

![배포 탭: viewer, 권한이 없어 비활성](/img/portal/deliveries-actions-viewer.png)

![배포 탭: developer, 이전 정상 버전이 없어 비활성](/img/portal/deliveries-actions-developer.png)

![배포 탭: release-manager](/img/portal/deliveries-actions-release-manager.png)

![배포 탭: team-admin](/img/portal/deliveries-actions-team-admin.png)

### 빌드 실행 버튼

![빌드 탭: viewer, build:Run 권한이 없어 비활성](/img/portal/builds-viewer.png)

![빌드 탭: developer](/img/portal/builds-developer.png)

![빌드 탭: release-manager](/img/portal/builds-release-manager.png)

![빌드 탭: team-admin](/img/portal/builds-team-admin.png)

### 관측 탭 트레이스·로그

viewer 는 트레이스·로그 자리에 권한 안내를 봅니다. developer 이상은 검색 조건과 결과를 봅니다(아래 캡처는 그 기간에 데이터가 없는 상태). release-manager, team-admin 화면은 developer 와 같았습니다.

![관측 탭: viewer](/img/portal/observe-access-viewer.png)

![관측 탭: developer](/img/portal/observe-access-developer.png)
