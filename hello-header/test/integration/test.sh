#!/usr/bin/env bash
# 통합테스트: compose up -> 검증 -> (성공/실패 무관) down
set -u
cd "$(dirname "$0")/../.."

PROXY=http://localhost:18000
ADMIN=http://localhost:18001
EXPECTED="from-kong"
rc=0

cleanup() {
  if [ "$rc" -ne 0 ]; then
    echo "--- kong logs ---"
    docker compose logs kong || true
  fi
  docker compose down -v --remove-orphans >/dev/null 2>&1
}
trap cleanup EXIT

fail() { echo "FAIL: $*"; rc=1; exit 1; }

docker compose up -d || fail "compose up"

echo "kong 헬스체크 대기 (최대 30초)..."
ready=0
for _ in $(seq 1 30); do
  if curl -fs "$ADMIN/status" >/dev/null 2>&1; then ready=1; break; fi
  sleep 1
done
[ "$ready" = 1 ] || fail "kong 이 30초 안에 준비되지 않음"

# httpbin 이 뜨고 route 가 반영될 때까지 잠시 재시도
for _ in $(seq 1 10); do
  code=$(curl -s -o /dev/null -w '%{http_code}' "$PROXY/anything")
  [ "$code" = 200 ] && break
  sleep 1
done
[ "$code" = 200 ] || fail "GET /anything 이 200 이 아님 (got $code)"

resp_headers=$(curl -s -D - -o /tmp/hello-header-body.json "$PROXY/anything")
body=$(cat /tmp/hello-header-body.json); rm -f /tmp/hello-header-body.json

echo "[1] access 단계: backend 가 받은 요청 헤더에 X-Hello 가 있어야 한다"
echo "$body" | grep -iq "\"X-Hello\": *\"$EXPECTED\"" || fail "응답 본문에 X-Hello: $EXPECTED 없음: $body"
echo "    OK"

echo "[2] header_filter 단계: 클라이언트 응답 헤더에 X-Hello-Resp 가 있어야 한다"
echo "$resp_headers" | tr -d '\r' | grep -iq "^X-Hello-Resp: $EXPECTED$" || fail "응답 헤더에 X-Hello-Resp: $EXPECTED 없음: $resp_headers"
echo "    OK"

echo "통합테스트 통과"
