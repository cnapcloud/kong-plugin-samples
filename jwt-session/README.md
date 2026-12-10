# jwt-session: Bearer JWT 검증 + 세션 쿠키

Bearer JWT(HS256 / RS256+JWKS)를 **한 번만** 검증하고, 이후에는 세션 쿠키로 통과시키는 플러그인. 외부 Lua 라이브러리 네 개를 쓴다.
파이프라인(`make all`), 디렉터리 구조, 빌드/테스트 방식, 번들 의존성 정책, 세션 플러그인 공통 패턴(신원 헤더 위조 방지 등)은 [루트 README](../README.md)를 본다. 여기서는 이 플러그인에만 해당하는 내용을 적는다.
불투명 토큰을 IdP에 확인하는 쪽은 [`../userinfo-session`](../userinfo-session/README.md)이다.

- 호스트 포트: `28000`(proxy) / `28001`(admin)
- 이미지: `jwt-session-kong:0.1.0`
- 추가로 필요한 것: `openssl` (통합테스트가 토큰을 직접 만든다), `nginx:alpine` 이미지(JWKS 서버)

| 라이브러리 | 용도 |
|---|---|
| `lua-resty-jwt` | HS256 / RS256 서명 검증, `exp` 필수 + 만료 검사 |
| `lua-resty-session` | 신원(`sub`, `email`, `userinfo`)을 암호화된 쿠키 세션에 저장 |
| `lua-resty-http` | JWKS 가져오기, `userinfo_url` 호출 |
| `lua-resty-openssl` | JWKS의 JWK를 PEM 공개키로 변환. `lua-resty-jwt`는 PEM만 받고 JWK 변환은 못 한다 |

넷 다 `kong:3.9.1`에 번들되어 있어 rockspec에는 주석으로만 남겼다. (`lua-resty-openssl`은 번들이라 주석에도 적지 않았다.)

## 플러그인 동작

| 순서 | 동작 |
|---|---|
| 1 | 유효한 세션 쿠키가 있으면 저장된 신원으로 `X-User-*` 헤더를 붙여 통과 (JWT·JWKS 조회 생략) |
| 2 | 없으면 `Authorization: Bearer <JWT>` 필요. 없거나 검증 실패면 `401` + `WWW-Authenticate` |
| 3 | (옵션) `userinfo_url`이 있으면 같은 토큰으로 GET 호출해 결과를 신원에 포함. 실패하면 `401` |
| 4 | 신원을 세션에 저장하고 `Set-Cookie` 발급, `X-User-*` 헤더를 붙여 통과 |

backend로 전달되는 헤더: `X-User-Sub`, `X-User-Email`(있을 때), `X-Userinfo`(userinfo JSON, 있을 때).

### 설정

| 항목 | 기본값 | 설명 |
|---|---|---|
| `secret` | 없음 | 설정하면 **HS256** 토큰을 받는다. 이 값으로만 검증 |
| `jwks_uri` | 없음 | 설정하면 **RS256** 토큰을 받는다. JWKS의 키로만 검증 |
| `jwks_cache_ttl` | `300` | JWKS 캐시 TTL(초). `kong.cache` 사용 |
| `jwks_refresh_cooldown` | `30` | 모르는 `kid`가 와서 JWKS를 다시 가져오는 최소 간격(초) |
| `session_secret` | (필수) | 세션 쿠키 암호화/서명 secret |
| `cookie_name` | `jwt_session` | 세션 쿠키 이름 |
| `session_ttl` | `300` | 세션 수명(초). rolling/absolute 타임아웃에 같은 값 적용, idling은 끔 |
| `userinfo_url` | 없음 | 설정하면 최초 로그인 시 호출 |
| `http_timeout` | `3000` | userinfo / JWKS 호출 timeout(ms) |

`secret`과 `jwks_uri` 중 **하나 이상 필수**다(스키마 `entity_checks`, Kong이 설정 로드 시 거부). 둘 다 두면 토큰 헤더의 `alg`로 갈라 HS256/RS256을 모두 받는다.

### RS256 / JWKS 처리

1. 토큰 헤더에서 `alg`, `kid`를 읽는다. RS256은 `kid`가 필수다.
2. `kid`에 맞는 키를 캐시된 JWKS에서 찾는다. JWKS는 `kty=RSA`이고 `use`가 없거나 `sig`인 키만 `kid → PEM` 표로 만들어 캐시한다. 변환에 실패한 키는 건너뛴다.
3. **모르는 `kid`**는 키 로테이션일 수 있어 JWKS를 한 번 다시 가져온다. 단 `jwks_refresh_cooldown` 안에서는 다시 가져오지 않는다. 임의의 `kid`를 계속 보내 IdP로 요청이 쏟아지는 것을 막기 위함이다.
4. PEM 공개키로 서명과 `exp`를 검증한다.

보안상 고정해 둔 것:
- **`alg`와 키 종류를 묶는다.** HS256은 `secret`으로만, RS256은 JWKS로만 검증한다. `jwks_uri`만 설정한 경로에서는 HS256 토큰을 받지 않는다. 공개키를 HS256 secret으로 써서 만든 토큰(alg confusion)이 통과하지 못한다.
- `alg: none`, HS384/512, RS384/512 등 그 밖의 `alg`는 거부한다.
- 헤더에 `x5c`, `x5u`, `jku`, `jwk`가 있으면 거부한다. 토큰이 스스로 검증 키를 가져오게 하지 않는다.

## 테스트

### 단위테스트
`resty.jwt`, `resty.session`, `resty.http`, `resty.openssl.pkey`, `cjson.safe`, `kong`, `ngx`를 전부 mock한다 (32건). 실제 라이브러리 동작은 통합테스트가 검증한다.

### 통합테스트 환경
- `test.sh`가 openssl로 HS256·RS256 토큰을 직접 만든다.
- RS256용 키쌍은 실행 때마다 `mktemp`에 새로 만들고, 공개키(JWKS)만 임시 디렉터리(`JWKS_DIR`)에 써서 `nginx:alpine` 컨테이너(`jwks`)가 서빙한다. 종료 시 삭제하며 수동 확인용 `.jwks/`는 건드리지 않는다.
- httpbin의 `/bearer`(Bearer가 있으면 200, 없으면 401)를 가짜 userinfo 엔드포인트로 쓴다.
- `docker-compose.yml`의 JWKS 서빙 디렉터리는 `${JWKS_DIR:-./.jwks}`이고, 없으면 compose가 실패한다(`create_host_path: false`). 빈 디렉터리가 자동으로 생겨 `/rs` 경로가 조용히 401만 내는 것을 막기 위함이다.
- `kong.yml`: route 세 개. 각각 쿠키 이름이 다르다.

  | route | 용도 | 비고 |
  |---|---|---|
  | `/anything` | HS256 | `strip_path: false` |
  | `/userinfo` | HS256 + userinfo | `/userinfo/anything` → upstream `/anything` |
  | `/rs` | RS256 + JWKS | 로테이션 확인용으로 쿨다운 1초. `/rs/anything` → upstream `/anything` |

### 통합테스트 항목

1. 토큰도 세션도 없음 → 401 + `WWW-Authenticate`
2. HS256: 서명 불일치 / 만료 / `exp` 없음 / Bearer 아님 → 401
3. HS256: 유효한 토큰 → 200, `Set-Cookie`, backend가 `X-User-Sub`, `X-User-Email` 수신
4. 쿠키만으로 재요청 → 200
5. 클라이언트가 보낸 `X-User-Sub: mallory` → 무시됨
6. 변조한 쿠키 → 401
7. `userinfo_url` 경로: 토큰 없음 → 401, 있으면 `X-Userinfo` 전달, 쿠키 재요청에도 유지
8. RS256 + JWKS: 유효한 토큰 → 200 + 쿠키, 쿠키만으로 재요청도 200
9. RS256 거부: 공격자 키로 서명(`kid=k1` 사칭) / 모르는 `kid` / `kid` 없음 / 만료 / payload 변조
10. alg 혼동: 공개키를 HS256 secret으로 만든 토큰(`kid=k1`)은 JWKS 경로에서 거부, RS256 토큰은 secret 경로에서 거부
11. 키 로테이션: JWKS에 없던 `k2`는 401 → 게시 후 쿨다운이 지나면 200, 기존 `k1`도 계속 유효
12. 위 401들이 **의도한 이유**로 났는지 Kong 로그의 거부 사유(`jwt rejected: ...`)로 확인

## 수동 확인

```bash
make jwks            # 테스트 JWKS(.jwks/jwks.json, 공개키)와 개인키(.keys/k1.pem) 생성. 이미 있으면 그대로 둔다
make image && docker compose up -d
```
`.jwks/`는 nginx가 서빙하므로 **공개키만** 둔다. 개인키는 `.keys/`에 따로 두며 둘 다 `.gitignore`에 들어 있다. 테스트 전용 키다.

```bash
b64() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
exp=$(( $(date +%s) + 300 ))

# HS256 (/anything) - secret 은 kong.yml 의 itest-jwt-secret
h=$(printf '%s' '{"alg":"HS256","typ":"JWT"}' | b64)
p=$(printf '%s' "{\"sub\":\"alice\",\"exp\":$exp}" | b64)
s=$(printf '%s' "$h.$p" | openssl dgst -sha256 -hmac itest-jwt-secret -binary | b64)
curl -s -c jar -H "Authorization: Bearer $h.$p.$s" localhost:28000/anything | grep -i x-user
curl -s -b jar localhost:28000/anything | grep -i x-user    # 토큰 없이 쿠키만

# RS256 (/rs) - .keys/k1.pem 으로 서명, kid=k1
h=$(printf '%s' '{"alg":"RS256","typ":"JWT","kid":"k1"}' | b64)
p=$(printf '%s' "{\"sub\":\"erin\",\"exp\":$exp}" | b64)
s=$(printf '%s' "$h.$p" | openssl dgst -sha256 -sign .keys/k1.pem -binary | b64)
curl -s -H "Authorization: Bearer $h.$p.$s" localhost:28000/rs/anything | grep -i x-user

docker compose down -v
```
정리: `make clean`은 `dist/`, `.jwks/`, `.keys/`와 compose 리소스를 지운다.

## 범위와 한계

- 지원 알고리즘은 HS256, RS256뿐이다. ES256/PS256, RS512 등은 다루지 않는다.
- JWKS 키는 RSA만 쓴다. `kid` 없는 토큰은 받지 않는다(JWKS에 키가 하나뿐이어도).
- JWKS 가져오기가 실패하면 `401`을 돌려준다. IdP 장애를 `503`으로 구분하거나 실패를 잠시 캐시하는 것은 하지 않아, 장애 중에는 토큰 검증마다 재시도한다. 단 세션이 있는 요청은 영향이 없다.
- `ssl_verify` 등 HTTPS 옵션은 `lua-resty-http` 기본값을 따른다. 사설 CA의 JWKS를 쓰려면 Kong의 `lua_ssl_trusted_certificate` 설정이 필요하다.
- 세션은 쿠키 저장소(기본값)를 쓴다. 서버 측 저장소(Redis 등)와 로그아웃(세션 폐기)은 다루지 않는다.
- 세션이 유효한 동안에는 JWT가 만료/폐기되어도 통과한다. `session_ttl`을 짧게 잡는 것으로 보완한다.
- RS256 키쌍은 통합테스트 실행 때마다 새로 만들어 저장소에 키를 두지 않는다.

## 검증 환경

Apple Silicon, `kong:3.9.1`에서 `make all` 통과 (단위테스트 32건, 통합테스트 12단계).
