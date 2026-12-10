#!/usr/bin/env bash
# 통합테스트: compose up -> 검증 -> (성공/실패 무관) down
# 테스트용 IdP(nginx, test/integration/idp.conf)가 토큰별로 고정된 userinfo 응답을 돌려준다.
set -u
cd "$(dirname "$0")/../.."

PROXY=http://localhost:38000
ADMIN=http://localhost:38001
TMP=$(mktemp -d)
rc=0

cleanup() {
  if [ "$rc" -ne 0 ]; then
    echo "--- kong logs ---"
    docker compose logs kong || true
  fi
  rm -rf "$TMP"
  docker compose down -v --remove-orphans >/dev/null 2>&1
}
trap cleanup EXIT

fail() { echo "FAIL: $*"; rc=1; exit 1; }

status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
check_status() { # check_status <기대코드> <설명> <curl 인자...>
  local want=$1 desc=$2 got; shift 2
  got=$(status "$@")
  [ "$got" = "$want" ] || fail "$desc: 기대 $want, 실제 $got"
  echo "    OK ($desc -> $got)"
}
# IdP(nginx) 가 받은 /userinfo 요청 수
idp_calls() { docker compose logs --no-log-prefix idp 2>&1 | grep -c 'GET /userinfo' || true; }

docker compose up -d || fail "compose up"

echo "kong 헬스체크 대기 (최대 30초)..."
ready=0
for _ in $(seq 1 30); do
  if curl -fs "$ADMIN/status" >/dev/null 2>&1; then ready=1; break; fi
  sleep 1
done
[ "$ready" = 1 ] || fail "kong 이 30초 안에 준비되지 않음"

# route 가 반영될 때까지 재시도 (토큰 없는 요청은 플러그인이 401 로 막는다)
for _ in $(seq 1 10); do
  code=$(status "$PROXY/anything")
  [ "$code" = 401 ] && break
  sleep 1
done
[ "$code" = 401 ] || fail "route 가 준비되지 않음 (got $code)"

echo "[1] 세션도 토큰도 없으면 401 + WWW-Authenticate, IdP 는 부르지 않는다"
hdrs=$(curl -s -D - -o /dev/null "$PROXY/anything")
echo "$hdrs" | tr -d '\r' | grep -iq '^WWW-Authenticate: Bearer' || fail "WWW-Authenticate 없음: $hdrs"
[ "$(idp_calls)" = 0 ] || fail "토큰이 없는데 IdP 가 호출됨"
echo "    OK"

echo "[2] IdP 가 모르는 토큰 / Bearer 아님 -> 401"
check_status 401 "무효 토큰" -H "Authorization: Bearer token-unknown" "$PROXY/anything"
check_status 401 "Basic"     -H "Authorization: Basic YTpi" "$PROXY/anything"

echo "[3] 유효한 토큰 -> 200, Set-Cookie 발급, backend 가 X-User-* 를 받는다"
hdrs=$(curl -s -D - -o "$TMP/body.json" -c "$TMP/jar" -H "Authorization: Bearer token-alice" "$PROXY/anything")
echo "$hdrs" | head -1 | grep -q ' 200' || fail "200 이 아님: $hdrs"
echo "$hdrs" | tr -d '\r' | grep -iq '^Set-Cookie: userinfo_session=' || fail "Set-Cookie 없음: $hdrs"
grep -iq '"X-User-Sub": *"alice"' "$TMP/body.json" || fail "X-User-Sub 없음: $(cat "$TMP/body.json")"
grep -iq '"X-User-Email": *"alice@example.com"' "$TMP/body.json" || fail "X-User-Email 없음: $(cat "$TMP/body.json")"
calls_after_login=$(idp_calls)
echo "    OK (IdP 호출 누적 $calls_after_login)"

echo "[4] 쿠키만으로 재요청 -> 200, IdP 를 다시 부르지 않는다"
curl -s -b "$TMP/jar" -o "$TMP/body2.json" -w '%{http_code}' "$PROXY/anything" | grep -q 200 || fail "쿠키 재요청이 200 이 아님"
grep -iq '"X-User-Sub": *"alice"' "$TMP/body2.json" || fail "쿠키 재요청에 X-User-Sub 없음: $(cat "$TMP/body2.json")"
[ "$(idp_calls)" = "$calls_after_login" ] || fail "쿠키 재요청에서 IdP 가 다시 호출됨 ($calls_after_login -> $(idp_calls))"
echo "    OK"

echo "[5] 클라이언트가 보낸 X-User-Sub 는 무시된다 (헤더 위조 방지)"
curl -s -b "$TMP/jar" -H "X-User-Sub: mallory" -o "$TMP/body3.json" "$PROXY/anything"
grep -iq '"X-User-Sub": *"alice"' "$TMP/body3.json" || fail "신원 헤더가 덮어써지지 않음: $(cat "$TMP/body3.json")"
grep -iq 'mallory' "$TMP/body3.json" && fail "위조한 헤더가 backend 에 전달됨: $(cat "$TMP/body3.json")"
echo "    OK"

echo "[6] 변조한 쿠키는 거부된다"
check_status 401 "변조 쿠키" -H "Cookie: userinfo_session=tampered" "$PROXY/anything"

echo "[7] email 이 없는 사용자(bob): X-User-Sub 만 전달되고 X-User-Email 은 없다"
curl -s -H "Authorization: Bearer token-bob" -o "$TMP/body4.json" "$PROXY/anything"
grep -iq '"X-User-Sub": *"bob"' "$TMP/body4.json" || fail "bob 의 X-User-Sub 없음: $(cat "$TMP/body4.json")"
grep -iq '"X-User-Email"' "$TMP/body4.json" && fail "email 이 없는데 X-User-Email 이 전달됨: $(cat "$TMP/body4.json")"
echo "    OK"

echo "[8] IdP 가 이상하면 클라이언트 잘못(401)이 아니다: sub 없는 응답 -> 502, IdP 장애 -> 503"
check_status 502 "sub 없는 userinfo" -H "Authorization: Bearer token-nosub" "$PROXY/anything"
check_status 503 "IdP 503"           -H "Authorization: Bearer token-down" "$PROXY/anything"

echo "[9] 세션 수명(session_ttl=2초): 직후에는 200, 만료되면 401"
curl -s -c "$TMP/jar2" -o /dev/null -H "Authorization: Bearer token-alice" "$PROXY/short/anything"
check_status 200 "발급 직후 쿠키" -b "$TMP/jar2" "$PROXY/short/anything"
sleep 3
check_status 401 "3초 뒤 쿠키"   -b "$TMP/jar2" "$PROXY/short/anything"

echo "[10] 401/502/503 이 의도한 이유로 났는지 Kong 로그의 사유로 확인"
logs=$(docker compose logs --no-log-prefix kong 2>&1)
expect_log() { # expect_log <설명> <로그에 있어야 할 문자열>
  echo "$logs" | grep -qF "$2" || fail "로그 사유 없음 ($1): '$2'"
  echo "    OK ($1)"
}
expect_log "IdP 가 토큰을 거부"   "userinfo rejected: userinfo returned 401"
expect_log "IdP 장애"             "userinfo failed: userinfo returned 503"
expect_log "응답에 sub 없음"      "userinfo failed: userinfo response has no sub"

echo "통합테스트 통과"
