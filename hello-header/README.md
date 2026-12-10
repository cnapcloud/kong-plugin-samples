# hello-header: 가장 작은 Kong 플러그인

요청/응답에 헤더 하나씩을 붙이는 최소 예제. 파이프라인(`make all`), 디렉터리 구조, 빌드/테스트 방식, 새 플러그인으로 바꾸는 방법은 [루트 README](../README.md)를 본다. 여기서는 이 플러그인에만 해당하는 내용을 적는다.

- 호스트 포트: `18000`(proxy) / `18001`(admin)
- 이미지: `hello-header-kong:0.1.0`
- 쓰는 라이브러리: 없음

## 플러그인 동작

| 단계 | 동작 |
|---|---|
| `access` | backend로 가는 요청에 `X-Hello: <config.message>` 추가 |
| `header_filter` | 클라이언트로 가는 응답에 `X-Hello-Resp: <config.message>` 추가 |

### 설정

| 항목 | 기본값 | 설명 |
|---|---|---|
| `message` | `hello` | 헤더 값 |

## 테스트

### 단위테스트
`kong.service.request.set_header`, `kong.response.set_header`를 mock해 넘어온 이름/값을 검증한다 (4건).

### 통합테스트
`kong.yml`은 route 하나(`/anything`, `strip_path: false`)에 `message: from-kong`을 설정한다. httpbin `/anything`이 받은 요청 헤더를 본문으로 돌려주는 점을 이용한다.

1. 응답 본문에 `"X-Hello": "from-kong"` → `access` 단계 검증
2. 응답 헤더에 `X-Hello-Resp: from-kong` → `header_filter` 단계 검증

## 수동 확인

```bash
make image && docker compose up -d
curl -s -D - -o /dev/null localhost:18000/anything | grep -i x-hello    # X-Hello-Resp: from-kong
curl -s localhost:18000/anything | grep -i x-hello                      # "X-Hello": "from-kong"
docker compose down -v
```

## 검증 환경

Apple Silicon, Docker 29.3.1, `kong:3.9.1`에서 `make all` 통과 (단위테스트 4건, access/header_filter 통합 검증).
