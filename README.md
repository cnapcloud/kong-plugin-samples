# Kong 플러그인 샘플 — 개발자 가이드

Kong 플러그인을 **개발 → 단위테스트 → 패키징 → 이미지 → 통합테스트**까지 Docker만으로 돌려 보는 샘플 모음이다.
로컬에 lua/luarocks를 설치할 필요가 없다.

이 문서는 세 플러그인이 **공통으로 따르는 개발 방식**을 다룬다. 플러그인마다 다른 부분(동작, 설정, 테스트 항목, 한계)은 각 디렉터리의 README에 있다.

- 기준: `kong:3.9.1` (DB-less 모드)
- 필요한 것: Docker(+ `docker compose`), `make`, `curl`, 인터넷(첫 실행 시 이미지와 luaunit 다운로드)
- `jwt-session`의 통합테스트는 `openssl`이 추가로 필요하다

## 플러그인

| 플러그인 | 보여 주는 것 | 쓰는 라이브러리 | 호스트 포트 (proxy / admin) |
|---|---|---|---|
| [hello-header](hello-header/README.md) | 가장 작은 플러그인. 요청/응답 헤더 추가 (`access`, `header_filter`) | 없음 | 18000 / 18001 |
| [userinfo-session](userinfo-session/README.md) | 불투명 토큰을 IdP userinfo로 확인하고 세션 쿠키로 유지. IdP 장애와 토큰 오류의 상태 코드 구분 | `lua-resty-http`, `lua-resty-session` | 38000 / 38001 |
| [jwt-session](jwt-session/README.md) | Bearer JWT(HS256/RS256+JWKS)를 한 번 검증하고 세션 쿠키로 유지. alg 혼동 방어, 키 로테이션 | `lua-resty-jwt`, `lua-resty-session`, `lua-resty-http`, `lua-resty-openssl` | 28000 / 28001 |

처음이라면 `hello-header` → `userinfo-session` → `jwt-session` 순서로 읽는 것을 권한다.

## 빠른 시작

각 플러그인 디렉터리 안에서 실행한다.

```bash
cd hello-header          # 또는 userinfo-session, jwt-session
make all                 # test → package → image → itest
```

| 명령 | 하는 일 | 산출물 |
|---|---|---|
| `make test` | 단위테스트. Kong 이미지 안에서 luaunit 실행 | 실패하면 에러 |
| `make package` | rockspec으로 `.rock` 패키징 | `dist/*.rock` (확인/배포용 선택 산출물) |
| `make image` | 최종 이미지 빌드. 단위테스트 통과가 선행 조건 | `<플러그인>-kong:0.1.0` |
| `make itest` | compose up → 검증 → down | 통과/실패 |
| `make clean` | `dist/`와 compose 리소스 정리 | |
| `make jwks` | (`jwt-session`만) 수동 확인용 테스트 키/JWKS 생성 | `.jwks/`, `.keys/` |

## 디렉터리 규약

빌드 파이프라인은 `common/`에 한 벌만 두고, 플러그인 디렉터리는 플러그인 고유의 것만 가진다.

```
.
├── common/
│   ├── Dockerfile                   # test → build → final 멀티스테이지 (ARG PLUGIN, KONG_VERSION)
│   └── common.mk                    # test / package / image / itest / all / clean 타깃
└── <plugin>/
    ├── kong/plugins/<plugin>/
    │   ├── handler.lua              # 플러그인 로직 (PDK)
    │   └── schema.lua               # 설정 스키마
    ├── test/
    │   ├── unit/test_handler.lua    # luaunit 단위테스트 (kong PDK mock)
    │   └── integration/test.sh      # curl 기반 통합테스트
    ├── kong-plugin-<plugin>-0.1.0-1.rockspec   # 패키징 정의
    ├── docker-compose.yml           # kong(DB-less) + httpbin (+ 플러그인별 보조 서비스)
    ├── kong.yml                     # 선언형 설정 (service / route / plugin)
    ├── Makefile                     # PLUGIN 이름을 정하고 common.mk 를 include
    └── .dockerignore
```

- 플러그인의 `Makefile`은 두세 줄이다.
  ```make
  PLUGIN := hello-header
  include ../common/common.mk
  ```
  플러그인 전용 타깃이나 `clean` 대상은 이 파일에 더한다(`jwt-session`의 `jwks`, `CLEAN_EXTRA`).
- 플러그인 디렉터리를 저장소 밖으로 따로 떼어 쓰려면 `common/`도 함께 가져가야 한다.
- 플러그인끼리 코드를 공유하지는 않는다. 공유하는 것은 빌드 설정뿐이다.

## 공통 개발 흐름

### 1. 플러그인 코드

- `handler.lua`는 `PRIORITY`, `VERSION`과 쓰는 단계(`access`, `header_filter` 등) 함수를 가진 테이블을 돌려준다.
- `schema.lua`는 `name`과 `config` 레코드를 정의한다. 필수 조합은 `entity_checks`로 Kong이 설정을 읽을 때 거부하게 한다. 비밀 값은 `encrypted = true`를 붙인다.
- 단계별 역할: 요청을 backend로 보내기 전에 보거나 막는 일은 `access`, 클라이언트로 가는 응답 헤더 변경은 `header_filter`.

### 2. 단위테스트

- `kong` 전역과 외부 라이브러리(`resty.*`, `cjson.safe`, `ngx`)를 **mock**해서 handler를 호출하고, mock에 기록된 호출을 검증한다. `setUp`에서 mock을 만들고 `tearDown`에서 원복한다.
- Dockerfile의 `test` 스테이지가 luaunit을 설치하고 `luajit test/unit/test_handler.lua`를 실행한다. 독립 실행 `luajit`에는 `ngx`와 `cjson`이 없어서 실제 라이브러리를 로드할 수 없으므로, 라이브러리를 쓰는 플러그인은 전부 mock한다.
- **테스트가 실패하면 `docker build`가 중단되어 최종 이미지가 만들어지지 않는다.** final 스테이지가 test 스테이지의 성공 마커 파일(`/tmp/unit-tests.ok`)을 `COPY`하기 때문이다.
- 한계: mock 테스트는 우리 코드의 분기와 호출 인자만 확인한다. 실제 라이브러리와 Kong이 맞물리는 동작은 통합테스트가 검증한다.

### 3. 패키징

- rockspec은 `build.type = "builtin"`으로 `kong.plugins.<이름>.handler`와 `.schema` 모듈을 소스 파일에 매핑한다.
- `build` 스테이지가 `luarocks make` → `luarocks pack`으로 `.rock`을 만들고, final 스테이지가 이를 설치한다. rockspec 매핑이 틀리면 이미지 빌드에서 실패한다.
- `make package`가 `dist/`로 꺼내는 `.rock`은 확인/배포용 선택 산출물이다. `dist/`는 `.gitignore`에 들어 있다.
- 플러그인 이름과 소스 디렉터리명이 달라도 rockspec의 `modules` 매핑만 맞으면 동작한다.

### 4. 이미지

`common/Dockerfile`은 `PLUGIN`과 `KONG_VERSION`을 빌드 인자로 받는다. `common.mk`가 아래처럼 호출한다.

```bash
docker build -f ../common/Dockerfile --build-arg PLUGIN=hello-header --build-arg KONG_VERSION=3.9.1 .
```

```dockerfile
FROM kong:${KONG_VERSION} AS test    # curl/unzip + luaunit 설치, 단위테스트, 성공 마커 생성
FROM kong:${KONG_VERSION} AS build   # zip 설치, luarocks make + pack → .rock
FROM kong:${KONG_VERSION}            # 마커 확인, .rock 설치, KONG_PLUGINS=bundled,<이름>, USER kong 복귀
```

Kong 버전은 `common/common.mk`의 `KONG_VERSION` 한 곳(기본 `3.9.1`)에서 정한다. 일회성으로 바꾸려면 `make image KONG_VERSION=<버전>`.

- 순정 Kong 이미지에는 `curl`, `unzip`, `zip`이 없다. test/build 스테이지에서만 apt로 설치하고 최종 이미지에는 넣지 않는다.
- `.dockerignore`가 `dist`, `Makefile`, `docker-compose.yml`, `kong.yml`(과 `jwt-session`의 `.jwks`, `.keys`)을 빌드 컨텍스트에서 뺀다. 설정 파일을 고쳐도 이미지 레이어 캐시가 깨지지 않게 하고, 키가 이미지에 들어가지 않게 한다.

### 5. 의존 라이브러리: 번들된 것은 rockspec에 적지 않는다

`kong:3.9.1`에는 아래 라이브러리가 이미 들어 있다.

```
lua-resty-http    0.17.2-0
lua-resty-session 4.0.5-1
lua-resty-jwt     0.2.3-0
lua-resty-openssl 1.5.1-1
```

확인: `docker run --rm --entrypoint luarocks kong:3.9.1 list`

- 번들된 라이브러리만 쓰면 rockspec `dependencies`는 `lua ~> 5.1`만 둔다. 번들 라이브러리를 `luarocks install`로 다시 받으면 버전 충돌이나 중복 설치 위험이 있고, 빌드가 네트워크에 의존하게 된다.
- 다른 Kong 버전이나 번들에 없는 이미지에 올릴 때만, rockspec에 주석으로 남겨 둔 의존성 줄을 푼다.
- 쓰는 라이브러리를 바꾸거나 Kong 버전을 올릴 때는 위 `luarocks list` 결과부터 다시 확인한다.

### 6. 통합테스트

`make itest`는 `test/integration/test.sh`를 실행한다.

- `docker-compose.yml`: `kong`(DB-less, `kong.yml`을 마운트) + `httpbin`. 플러그인에 따라 보조 서비스가 더해진다(`userinfo-session`은 테스트용 IdP, `jwt-session`은 JWKS 서버).
- `test.sh`의 공통 골격:
  1. `compose up` 후 Admin API(`/status`)가 뜰 때까지 최대 30초 대기
  2. route가 반영될 때까지 재시도
  3. 단계별로 `[N] 무엇을 검증하는지` 출력 후 curl로 확인. 하나라도 틀리면 `fail`
  4. 실패하면 `docker compose logs kong` 출력. 성공/실패와 무관하게 `trap`으로 `down -v` 실행
- 거부(401/502/503) 테스트는 상태 코드만 보지 않는다. **Kong 로그의 거부 사유**까지 확인한다. 토큰이나 요청을 잘못 만들어도 같은 상태 코드가 나오기 때문에, 의도한 이유로 거부됐는지 봐야 테스트가 의미를 가진다.
- `kong.yml`의 route는 upstream에 어떤 경로가 가는지 의식해서 쓴다. `strip_path: false`면 `/anything`이 그대로 가고, 기본값(`true`)이면 매칭된 경로가 잘려 upstream에 `/`가 간다(httpbin 인덱스 HTML이 돌아온다).
- 호스트 포트와 compose 프로젝트명(`name:`)은 플러그인마다 다르게 둔다. 세 플러그인을 동시에 띄워도 충돌하지 않는다. 포트는 플러그인마다 10000씩 올린다: `hello-header` 18000/18001, `jwt-session` 28000/28001, `userinfo-session` 38000/38001. 새 플러그인은 48000/48001부터 쓴다.
- 통합테스트의 secret 값은 테스트 전용이다. 실제 환경에서 쓰지 않는다.

## 세션 플러그인 공통 패턴

`userinfo-session`과 `jwt-session`은 같은 설계를 따른다. 새 인증 플러그인을 만들 때도 지킨다.

- **신원 헤더는 항상 지우고 다시 채운다.** 클라이언트가 `X-User-Sub` 같은 헤더를 보내도 backend에는 플러그인이 만든 값만 간다(헤더 위조 방지).
- **세션이 있으면 IdP/JWKS를 부르지 않는다.** 검증은 로그인(세션 시작) 때 한 번이다. 대신 세션이 유효한 동안에는 토큰이 폐기되어도 통과하므로 `session_ttl`을 짧게 잡는다.
- **누구 잘못인지에 따라 상태 코드를 나눈다.** 클라이언트 토큰 문제는 `401` + `WWW-Authenticate`, IdP 장애는 `503`(`WWW-Authenticate` 없이), IdP 응답 이상은 `502`, 세션 저장 실패는 `500`. IdP 장애를 `401`로 주면 클라이언트가 토큰을 버리고 다시 로그인하려 한다.
- 세션 쿠키는 route마다 `cookie_name`을 다르게 줘서 같은 호스트의 쿠키가 섞이지 않게 한다.
- 변조한 쿠키는 `401`이다.

## 새 플러그인 만들기

가장 가까운 샘플 디렉터리를 복사해 이름을 바꾸고 로직과 검증만 교체한다.
라이브러리 없이 시작하면 `hello-header`, 세션이 필요하면 `userinfo-session`이 출발점으로 알맞다.

```bash
cp -R hello-header my-plugin && cd my-plugin
grep -rl 'hello-header' . --exclude-dir=dist       # 바꿀 곳 목록 (dist/ 가 있으면 지워도 된다)
```

| 파일 | 바꿀 것 |
|---|---|
| `kong/plugins/hello-header/` | 디렉터리명, `handler.lua`(로직), `schema.lua`(`name`과 `config`) |
| `*.rockspec` | 파일명(`kong-plugin-<이름>-<버전>.rockspec`), `package`, `version`, `modules`의 키/경로, 필요하면 `dependencies` |
| `Makefile` | `PLUGIN := <이름>` 한 줄 |
| `docker-compose.yml` | `name`, kong 이미지 태그(`<이름>-kong:0.1.0`), **호스트 포트** (다른 플러그인과 겹치지 않게) |
| `kong.yml` | 플러그인 이름과 `config` |
| `test/unit/test_handler.lua` | mock 대상 PDK 호출과 검증 케이스 |
| `test/integration/test.sh` | `PROXY`/`ADMIN` 포트, 검증할 헤더/응답 |

Dockerfile은 고칠 필요가 없다. rockspec 파일명이 `kong-plugin-<PLUGIN>-*.rockspec` 패턴이고 `KONG_PLUGINS`는 `PLUGIN` 값으로 채워진다. 단위테스트 파일 경로(`test/unit/test_handler.lua`)는 `common/Dockerfile`이 고정으로 쓰므로 바꾸지 않는다.

## 수동 확인

`make image` 후 compose로 띄워 직접 호출해 본다. 플러그인별 명령은 각 README의 "수동 확인"에 있다.

```bash
make image && docker compose up -d
curl -s localhost:<proxy 포트>/anything
docker compose logs kong
docker compose down -v
```

## 문제 해결

| 증상 | 원인 / 해결 |
|---|---|
| `luarocks install`이 "no downloader tool available" | 순정 Kong 이미지에 curl 없음. Dockerfile에서 apt로 설치 (적용됨) |
| `luarocks pack`이 "'zip' program not found" | build 스테이지에 zip 설치 (적용됨) |
| `/anything` 응답이 HTML | route에 `strip_path: false` 누락 |
| 포트 충돌 | 18000/18001, 28000/28001, 38000/38001을 쓰는 프로세스 확인 |
| 다른 compose 프로젝트와 컨테이너가 섞임 | `docker-compose.yml`의 `name`으로 프로젝트명을 분리해 둠 |
| `jwt-session`: `bind source path does not exist` | `make jwks`로 `.jwks/`를 먼저 만든다 (`make itest`는 임시 디렉터리를 알아서 만든다) |
| 단위테스트는 통과하는데 이미지에서 플러그인이 안 뜸 | rockspec `modules` 매핑, `KONG_PLUGINS`의 이름, `schema.lua`의 `name`이 서로 같은지 확인 |
| 통합테스트가 실패 | 출력되는 `--- kong logs ---`부터 읽는다. 거부 사유(`... rejected: ...`)가 적혀 있다 |

## 범위

이 샘플은 DB-less 모드의 최소 구성이다. 다음은 다루지 않는다.

- DB 모드(Postgres)와 Admin API로 개별 엔티티 등록 (DB-less에서는 `POST /config`로 설정 전체 교체만 가능)
- Kong 자체 테스트 프레임워크(`busted`/`spec.helpers`, Pongo)
- 멀티 아키텍처 빌드, 레지스트리 푸시, CI 연동, LuaRocks 서버 배포
- 플러그인 간 Lua 코드 공유 (빌드 설정만 `common/`에서 공유한다)
