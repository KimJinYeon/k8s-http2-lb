# k8s-http2-lb

이 데모는 Kubernetes ClusterIP(L4) 환경에서 HTTP/1.1과 HTTP/2의 로드밸런싱 동작 차이를 보여줍니다.

영문 문서: `README.md`

## 사전 준비

- Docker
- kubectl + Kubernetes cluster (예: Docker Desktop, kind, minikube)

## 빠른 시작

```bash
# 단일 클라이언트 테스트
./run.sh run

# 멀티 클라이언트 테스트 (manifest-multi.yaml의 parallelism 사용)
./run.sh multi
```

## 구조

```
├── server/          # h2c 지원 백엔드 서버 (Go)
├── client/          # HTTP/1.1 vs HTTP/2 비교 클라이언트 (Go)
├── manifest.yaml    # Backend Deployment + ClusterIP Service + Single Client Job
├── manifest-multi.yaml  # Multi-client Job (completions/parallelism configurable)
└── run.sh           # Build, deploy, test, cleanup 자동화
```

## 명령어

| Command | Description |
|---|---|
| `run` / `single` | 단일 client pod에서 HTTP/1.1, HTTP/2 요청 테스트 실행 |
| `multi` | 여러 client pod를 병렬 실행 (`manifest-multi.yaml` 기준) |
| `cleanup` | 클러스터 테스트 리소스 삭제 |

## 분산 지표 해석

결과 출력에는 프로토콜별 분산 지표가 함께 표시됩니다.

- **Jain's Fairness Index (메인 지표)**
  - 공식: `J = (sum(x_i)^2) / (n * sum(x_i^2))`
  - 범위: `0 < J <= 1`
  - 해석: `1.0`에 가까울수록 Pod 간 분산이 고릅니다.
- **CV: Coefficient of Variation (보조 지표)**
  - 공식: `CV = stddev(x_i) / mean(x_i)`
  - 범위: `CV >= 0`
  - 해석: `0.0`에 가까울수록 분산이 고릅니다.

여기서 `x_i`는 각 Pod가 처리한 요청 수, `n`은 백엔드 Pod 개수입니다.

### 실무 해석 가이드

- `Jain >= 0.90` 그리고 `CV <= 0.20`: 대체로 균등 분산
- `Jain 0.70-0.90` 그리고 `CV 0.20-0.60`: 중간 수준 편차
- `Jain < 0.70` 또는 `CV > 0.60`: 쏠림이 뚜렷함

권장 방식은 Jain을 메인으로 보고, CV로 편차 크기를 보조 확인하는 것입니다.

### 주의사항

- 표본 수(요청 수)가 너무 작으면 랜덤 변동이 커져 해석이 흔들릴 수 있습니다.
- 백엔드 Pod 수가 바뀌면 기대 분포 기준도 함께 바뀝니다.
- keep-alive 및 HTTP/2 멀티플렉싱 특성 때문에 요청 수가 많아도 연결 단위 쏠림이 나타날 수 있습니다.


