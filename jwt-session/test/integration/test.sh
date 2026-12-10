#!/usr/bin/env bash
# 통합테스트: compose up -> 검증 -> (성공/실패 무관) down
set -u
cd "$(dirname "$0")/../.."

PROXY=http://localhost:28000
ADMIN=http://localhost:28001
JWT_SECRET=itest-jwt-secret   # kong.yml 의 secret 과 같아야 한다
TMP=$(mktemp -d)
# JWKS 는 임시 디렉터리에 둔다 (수동 확인용 .jwks/ 를 덮어쓰거나 지우지 않는다).
# nginx 컨테이너가 읽어야 하므로 TMP(700) 와 별도로 만들고 권한을 연다.
JWKS_DIR=$(mktemp -d); chmod 755 "$JWKS_DIR"; export JWKS_DIR
. test/integration/jwks-lib.sh
rc=0

cleanup() {
  if [ "$rc" -ne 0 ]; then
    echo "--- kong logs ---"
    docker compose logs kong || true
  fi
  rm -rf "$TMP" "$JWKS_DIR"
  docker compose down -v --remove-orphans >/dev/null 2>&1
}
trap cleanup EXIT

fail() { echo "FAIL: $*"; rc=1; exit 1; }

# ---- HS256 JWT 생성 (openssl 만 사용)
make_jwt() { # make_jwt <secret> <payload-json> [header-json]
  local h p s hdr='{"alg":"HS256","typ":"JWT"}'
  [ $# -ge 3 ] && hdr=$3
  h=$(printf '%s' "$hdr" | b64url)
  p=$(printf '%s' "$2" | b64url)
  s=$(printf '%s' "$h.$p" | openssl dgst -sha256 -hmac "$1" -binary | b64url)
  printf '%s.%s.%s' "$h" "$p" "$s"
}

# ---- RS256: 키쌍은 실행 때마다 mktemp 에 만들고(디스크에 남기지 않는다), 공개키만 JWKS 로 서빙한다
make_rs_jwt() { # make_rs_jwt <pem> <header-json> <payload-json>
  local h p s
  h=$(printf '%s' "$2" | b64url)
  p=$(printf '%s' "$3" | b64url)
  s=$(printf '%s' "$h.$p" | openssl dgst -sha256 -sign "$1" -binary | b64url)
  printf '%s.%s.%s' "$h" "$p" "$s"
}
write_jwks() { # write_jwks <jwk>...  (JWK 들을 keys 배열로 묶어 $JWKS_DIR/jwks.json 에 쓴다)
  local out="" j
  for j in "$@"; do out="${out:+$out,}$j"; done
  printf '{"keys":[%s]}' "$out" > "$JWKS_DIR/jwks.json"
  chmod 644 "$JWKS_DIR/jwks.json"
}

now=$(date +%s)
new_rsa_key "$TMP/k1.pem"; new_rsa_key "$TMP/k2.pem"; new_rsa_key "$TMP/attacker.pem"
JWK1=$(jwk_for "$TMP/k1.pem" k1)
JWK2=$(jwk_for "$TMP/k2.pem" k2)
write_jwks "$JWK1"          # 처음에는 k1 만 게시한다 (k2 는 로테이션 시험용)
RS_GOOD=$(make_rs_jwt "$TMP/k1.pem" '{"alg":"RS256","typ":"JWT","kid":"k1"}' "{\"sub\":\"carol\",\"email\":\"carol@example.com\",\"exp\":$((now + 300))}")
GOOD=$(make_jwt "$JWT_SECRET" "{\"sub\":\"alice\",\"email\":\"alice@example.com\",\"exp\":$((now + 300))}")
BAD_SIG=$(make_jwt "wrong-secret" "{\"sub\":\"alice\",\"exp\":$((now + 300))}")
EXPIRED=$(make_jwt "$JWT_SECRET" "{\"sub\":\"alice\",\"exp\":$((now - 60))}")
NO_EXP=$(make_jwt "$JWT_SECRET" '{"sub":"alice"}')

status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
check_status() { # check_status <기대코드> <설명> <curl 인자...>
  local want=$1 desc=$2 got; shift 2
  got=$(status "$@")
  [ "$got" = "$want" ] || fail "$desc: 기대 $want, 실제 $got"
  echo "    OK ($desc -> $got)"
}

docker compose up -d || fail "compose up"

echo "kong 헬스체크 대기 (최대 30초)..."
ready=0
for _ in $(seq 1 30); do
  if curl -fs "$ADMIN/status" >/dev/null 2>&1; then ready=1; break; fi
  sleep 1
done
[ "$ready" = 1 ] || fail "kong 이 30초 안에 준비되지 않음"

# httpbin 이 뜨고 route 가 반영될 때까지 재시도 (토큰 없는 요청은 플러그인이 401 로 막는다)
for _ in $(seq 1 10); do
  code=$(status "$PROXY/anything")
  [ "$code" = 401 ] && break
  sleep 1
done
[ "$code" = 401 ] || fail "route 가 준비되지 않음 (got $code)"

echo "[1] 세션도 토큰도 없으면 401 + WWW-Authenticate"
hdrs=$(curl -s -D - -o /dev/null "$PROXY/anything")
echo "$hdrs" | tr -d '\r' | grep -iq '^WWW-Authenticate: Bearer' || fail "WWW-Authenticate 없음: $hdrs"
echo "    OK"

echo "[2] 잘못된 토큰은 401 (서명 불일치 / 만료 / exp 없음 / Bearer 아님)"
check_status 401 "서명 불일치" -H "Authorization: Bearer $BAD_SIG" "$PROXY/anything"
check_status 401 "만료"       -H "Authorization: Bearer $EXPIRED" "$PROXY/anything"
check_status 401 "exp 없음"   -H "Authorization: Bearer $NO_EXP" "$PROXY/anything"
check_status 401 "Basic"      -H "Authorization: Basic YTpi" "$PROXY/anything"

echo "[3] 유효한 토큰 -> 200, Set-Cookie 발급, backend 가 X-User-* 를 받는다"
hdrs=$(curl -s -D - -o "$TMP/body.json" -c "$TMP/jar" -H "Authorization: Bearer $GOOD" "$PROXY/anything")
echo "$hdrs" | head -1 | grep -q ' 200' || fail "200 이 아님: $hdrs"
echo "$hdrs" | tr -d '\r' | grep -iq '^Set-Cookie: jwt_session=' || fail "Set-Cookie 없음: $hdrs"
grep -iq '"X-User-Sub": *"alice"' "$TMP/body.json" || fail "X-User-Sub 없음: $(cat "$TMP/body.json")"
grep -iq '"X-User-Email": *"alice@example.com"' "$TMP/body.json" || fail "X-User-Email 없음: $(cat "$TMP/body.json")"
echo "    OK"

echo "[4] 쿠키만으로 재요청 -> 200 (토큰 없이 통과)"
curl -s -b "$TMP/jar" -o "$TMP/body2.json" -w '%{http_code}' "$PROXY/anything" | grep -q 200 || fail "쿠키 재요청이 200 이 아님"
grep -iq '"X-User-Sub": *"alice"' "$TMP/body2.json" || fail "쿠키 재요청에 X-User-Sub 없음: $(cat "$TMP/body2.json")"
echo "    OK"

echo "[5] 클라이언트가 보낸 X-User-Sub 는 무시된다 (헤더 위조 방지)"
curl -s -b "$TMP/jar" -H "X-User-Sub: mallory" -o "$TMP/body3.json" "$PROXY/anything"
grep -iq '"X-User-Sub": *"alice"' "$TMP/body3.json" || fail "신원 헤더가 덮어써지지 않음: $(cat "$TMP/body3.json")"
grep -iq 'mallory' "$TMP/body3.json" && fail "위조한 헤더가 backend 에 전달됨: $(cat "$TMP/body3.json")"
echo "    OK"

echo "[6] 변조한 쿠키는 거부된다"
check_status 401 "변조 쿠키" -H "Cookie: jwt_session=tampered" "$PROXY/anything"

echo "[7] userinfo_url 설정: 토큰이 없으면 401, 있으면 userinfo 가 세션에 저장되어 X-Userinfo 로 전달"
check_status 401 "토큰 없음" "$PROXY/userinfo/anything"
curl -s -c "$TMP/jar2" -H "Authorization: Bearer $GOOD" -o "$TMP/body4.json" "$PROXY/userinfo/anything"
# httpbin 이 JSON 안의 따옴표를 \" 로 이스케이프하므로 키 이름만 느슨하게 맞춘다
grep -iq '"X-Userinfo": *".*authenticated' "$TMP/body4.json" || fail "X-Userinfo 없음: $(cat "$TMP/body4.json")"
# 두 번째 요청은 쿠키만으로 통과하고, 저장해 둔 userinfo 가 그대로 전달된다
curl -s -b "$TMP/jar2" -o "$TMP/body5.json" "$PROXY/userinfo/anything"
grep -iq '"X-Userinfo": *".*authenticated' "$TMP/body5.json" || fail "쿠키 재요청에 X-Userinfo 없음: $(cat "$TMP/body5.json")"
echo "    OK"

echo "[8] RS256 + JWKS: 유효한 토큰 -> 200, Set-Cookie, X-User-*; 쿠키만으로 재요청도 200"
hdrs=$(curl -s -D - -o "$TMP/body6.json" -c "$TMP/jar3" -H "Authorization: Bearer $RS_GOOD" "$PROXY/rs/anything")
echo "$hdrs" | head -1 | grep -q ' 200' || fail "RS256 유효 토큰이 200 이 아님: $hdrs"
echo "$hdrs" | tr -d '\r' | grep -iq '^Set-Cookie: jwt_session_rs=' || fail "Set-Cookie 없음: $hdrs"
grep -iq '"X-User-Sub": *"carol"' "$TMP/body6.json" || fail "X-User-Sub 없음: $(cat "$TMP/body6.json")"
curl -s -b "$TMP/jar3" -o "$TMP/body7.json" "$PROXY/rs/anything"
grep -iq '"X-User-Sub": *"carol"' "$TMP/body7.json" || fail "쿠키 재요청에 X-User-Sub 없음: $(cat "$TMP/body7.json")"
echo "    OK"

echo "[9] RS256 거부: 다른 키로 서명(kid 사칭) / 모르는 kid / kid 없음 / 만료 / 변조"
# 토큰은 변수에 먼저 만든다 (macOS bash 3.2 는 "$(f "{\"a\":$((x))}")" 같은 중첩 인용을 잘못 쪼갠다)
H_K1='{"alg":"RS256","typ":"JWT","kid":"k1"}'
P_OK="{\"sub\":\"mallory\",\"exp\":$((now + 300))}"
P_OLD="{\"sub\":\"mallory\",\"exp\":$((now - 60))}"
P_ROOT="{\"sub\":\"root\",\"exp\":$((now + 300))}"
T_ATTACKER=$(make_rs_jwt "$TMP/attacker.pem" "$H_K1" "$P_OK")
T_UNKNOWN_KID=$(make_rs_jwt "$TMP/k1.pem" '{"alg":"RS256","typ":"JWT","kid":"nope"}' "$P_OK")
T_NO_KID=$(make_rs_jwt "$TMP/k1.pem" '{"alg":"RS256","typ":"JWT"}' "$P_OK")
T_EXPIRED=$(make_rs_jwt "$TMP/k1.pem" "$H_K1" "$P_OLD")
# 정상 토큰의 payload 만 바꿔 치기 (서명은 그대로)
T_TAMPERED="$(printf '%s' "$RS_GOOD" | cut -d. -f1).$(printf '%s' "$P_ROOT" | b64url).$(printf '%s' "$RS_GOOD" | cut -d. -f3)"
check_status 401 "공격자 키로 서명, kid=k1" -H "Authorization: Bearer $T_ATTACKER" "$PROXY/rs/anything"
check_status 401 "모르는 kid"               -H "Authorization: Bearer $T_UNKNOWN_KID" "$PROXY/rs/anything"
check_status 401 "kid 없음"                 -H "Authorization: Bearer $T_NO_KID" "$PROXY/rs/anything"
check_status 401 "만료"                     -H "Authorization: Bearer $T_EXPIRED" "$PROXY/rs/anything"
check_status 401 "payload 변조"             -H "Authorization: Bearer $T_TAMPERED" "$PROXY/rs/anything"

echo "[10] alg 혼동 방지: 공개키를 HS256 secret 으로 쓴 토큰 / 경로별 alg 분리"
openssl rsa -in "$TMP/k1.pem" -pubout -out "$TMP/k1.pub.pem" 2>/dev/null
# 공격자는 JWKS 의 k1 공개키를 HS256 secret 으로 삼아, kid=k1 인 HS256 토큰을 만든다
CONFUSED=$(make_jwt "$(cat "$TMP/k1.pub.pem")" "{\"sub\":\"mallory\",\"exp\":$((now + 300))}" '{"alg":"HS256","typ":"JWT","kid":"k1"}')
# JWKS 경로는 RS256 만 받으므로 HS256 은 kid 가 맞아도 거부된다
check_status 401 "JWKS 경로에 HS256" -H "Authorization: Bearer $CONFUSED" "$PROXY/rs/anything"
check_status 401 "secret 경로에 RS256" -H "Authorization: Bearer $RS_GOOD" "$PROXY/anything"

echo "[11] 키 로테이션: JWKS 에 없던 k2 는 401, 게시 후에는 쿨다운(1초) 지나 200"
RS_K2=$(make_rs_jwt "$TMP/k2.pem" '{"alg":"RS256","typ":"JWT","kid":"k2"}' "{\"sub\":\"dave\",\"exp\":$((now + 300))}")
check_status 401 "게시 전 k2" -H "Authorization: Bearer $RS_K2" "$PROXY/rs/anything"
write_jwks "$JWK1" "$JWK2"
sleep 2
check_status 200 "게시 후 k2" -H "Authorization: Bearer $RS_K2" "$PROXY/rs/anything"
check_status 200 "기존 k1 도 계속 유효" -H "Authorization: Bearer $RS_GOOD" "$PROXY/rs/anything"

echo "[12] 401 이 의도한 이유로 났는지 Kong 로그의 거부 사유로 확인"
logs=$(docker compose logs --no-log-prefix kong 2>&1)
expect_log() { # expect_log <설명> <로그에 있어야 할 문자열>
  echo "$logs" | grep -qF "jwt rejected: $2" || fail "거부 사유 없음 ($1): 'jwt rejected: $2'"
  echo "    OK ($1)"
}
expect_log "HS256 서명 불일치"        "signature mismatch"
expect_log "RS256 서명 불일치/변조"   "Verification failed"
expect_log "모르는 kid"               "unknown kid nope"
expect_log "kid 없음"                 "missing kid"
expect_log "만료"                     "'exp' claim expired"
expect_log "exp 없음"                 "'exp' claim is required"
expect_log "JWKS 경로에 HS256"        "unsupported alg HS256"
expect_log "secret 경로에 RS256"      "unsupported alg RS256"

echo "통합테스트 통과"
