# userinfo-session: 불투명 토큰 확인 + 세션 쿠키

불투명(opaque) access token을 IdP의 userinfo 엔드포인트로 확인하고, 확인된 신원을 세션 쿠키에 저장하는 플러그인.
파이프라인(`make all`), 디렉터리 구조, 빌드/테스트 방식, 세션 플러그인 공통 패턴(신원 헤더 위조 방지 등)은 [루트 README](../README.md)를 본다. 여기서는 이 플러그인에만 해당하는 내용을 적는다.
JWT를 직접 검증하는 쪽은 [`../jwt-session`](../jwt-session/README.md)이다.

- 호스트 포트: `38000`(proxy) / `38001`(admin)
- 이미지: `userinfo-session-kong:0.1.0`
- 쓰는 라이브러리 (둘 다 `kong:3.9.1`에 번들, rockspec에는 주석으로만 남김): `lua-resty-http`(userinfo 호출), `lua-resty-session`(신원을 암호화된 쿠키 세션에 저장)

## 플러그인 동작

JWT와 달리 토큰 자체에는 정보가 없어서 서명으로 검증할 수 없고, 유효한지는 IdP에 물어봐야 한다. 그 결과를 세션에 두면 이후 요청은 IdP를 다시 부르지 않는다.

| 순서 | 동작 |
|---|---|
| 1 | 유효한 세션 쿠키가 있으면 저장된 신원으로 `X-User-*` 헤더를 붙여 통과. **IdP를 부르지 않는다** |
| 2 | 없으면 `Authorization: Bearer <token>` 필요. 없으면 `401` + `WWW-Authenticate` |
| 3 | `userinfo_url`로 `GET` (같은 Bearer). 응답 `200`이고 `sub`가 있으면 성공 |
| 4 | 신원(`sub`, `email`)을 세션에 저장하고 `Set-Cookie` 발급, `X-User-*` 헤더를 붙여 통과 |

backend로 전달되는 헤더: `X-User-Sub`, `X-User-Email`(있을 때).

### 실패 처리

| IdP 쪽 결과 | 클라이언트 응답 | 이유 |
|---|---|---|
| `401` / `403` | `401` + `WWW-Authenticate` | 토큰이 틀렸다. 클라이언트가 고칠 수 있다 |
| 연결 실패, timeout, 그 밖의 상태(5xx 등) | `503` | IdP 장애. 클라이언트 잘못이 아니므로 `WWW-Authenticate`를 붙이지 않는다 |
| `200`인데 JSON이 아니거나 `sub`가 없음 | `502` | IdP 응답이 비정상이다 |
| 세션 저장 실패 | `500` | |

### 설정

| 항목 | 기본값 | 설명 |
|---|---|---|
| `userinfo_url` | (필수) | IdP의 userinfo 엔드포인트. `200` + `{"sub": ...}` JSON이어야 한다 |
| `session_secret` | (필수) | 세션 쿠키 암호화/서명 secret |
| `cookie_name` | `userinfo_session` | 세션 쿠키 이름 |
| `session_ttl` | `300` | 세션 수명(초). rolling/absolute 타임아웃에 같은 값 적용, idling은 끔 |
| `http_timeout` | `3000` | userinfo 호출 timeout(ms) |
| `ssl_verify` | `true` | `userinfo_url`이 https일 때 서버 인증서 검증 여부 |

## 테스트

### 단위테스트
`resty.session`, `resty.http`, `cjson`, `kong`을 mock한다 (17건).

### 테스트용 IdP
`docker-compose.yml`의 `idp`(nginx)가 `test/integration/idp.conf`대로 응답한다. 토큰 값으로 분기하는 고정 설정이라 키나 secret이 없다.

| 토큰 | userinfo 응답 |
|---|---|
| `token-alice` | `200` `{"sub":"alice","email":"alice@example.com"}` |
| `token-bob` | `200` `{"sub":"bob"}` (email 없음) |
| `token-nosub` | `200` `{"email":"nosub@example.com"}` (sub 없는 비정상 응답) |
| `token-down` | `503` (IdP 장애) |
| 그 밖의 값 | `401` |

### `kong.yml`
route 두 개: `/anything`(기본), `/short`(`session_ttl: 2`, 세션 만료 확인용. `/short/anything` → upstream `/anything`).

### 통합테스트 항목

1. 토큰도 세션도 없음 → 401 + `WWW-Authenticate`, IdP 호출 0회
2. IdP가 모르는 토큰 / Bearer 아님 → 401
3. `token-alice` → 200, `Set-Cookie`, backend가 `X-User-Sub`, `X-User-Email` 수신
4. 쿠키만으로 재요청 → 200이고 **IdP 호출 횟수가 늘지 않음**(nginx 로그의 `GET /userinfo` 수로 확인)
5. 클라이언트가 보낸 `X-User-Sub: mallory` → 무시됨
6. 변조한 쿠키 → 401
7. email 없는 사용자(`token-bob`) → `X-User-Sub`만 전달
8. `token-nosub` → 502, `token-down` → 503 (401이 아니다)
9. `session_ttl=2` 경로: 발급 직후 쿠키는 200, 3초 뒤에는 401
10. 위 401/502/503이 의도한 이유로 났는지 Kong 로그의 사유로 확인

## 수동 확인

```bash
make image && docker compose up -d
curl -s -c jar -H "Authorization: Bearer token-alice" localhost:38000/anything | grep -i x-user
curl -s -b jar localhost:38000/anything | grep -i x-user          # 토큰 없이 쿠키만 (IdP 를 부르지 않는다)
docker compose logs --no-log-prefix idp | grep 'GET /userinfo'     # IdP 가 받은 호출
docker compose down -v
```

## 범위와 한계

- 토큰을 로컬에서 검증하지 않는다. 세션이 유효한 동안에는 IdP에서 토큰이 폐기되어도 통과한다. `session_ttl`을 짧게 잡는 것으로 보완한다.
- 로그인(세션 시작)할 때만 IdP를 부른다. 같은 토큰으로 세션 없이 요청이 몰리면 요청마다 IdP를 호출한다(캐시 없음).
- 세션은 쿠키 저장소(기본값)를 쓴다. 서버 측 저장소(Redis 등)와 로그아웃(세션 폐기)은 다루지 않는다.
- userinfo 응답에서 `sub`와 `email`만 쓴다. 다른 claim 전달이나 RFC 7662 토큰 인트로스펙션(POST + client 인증)은 다루지 않는다.

## 검증 환경

Apple Silicon, `kong:3.9.1`에서 `make all` 통과 (단위테스트 17건, 통합테스트 10단계).
