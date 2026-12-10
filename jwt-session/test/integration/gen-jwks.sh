#!/usr/bin/env bash
# 수동 확인용 테스트 JWKS 를 만든다 (이미 있으면 그대로 둔다). 통합테스트(test.sh)는 이 파일을 쓰지 않는다.
#   .jwks/jwks.json  공개키(JWKS)  - nginx 컨테이너가 서빙한다
#   .keys/k1.pem     개인키        - 토큰 서명용. 서빙 디렉터리 밖에 두며 저장소에 올리지 않는다 (.gitignore)
# 테스트 전용 키다. 실제 환경에서 쓰지 말 것.
set -eu
cd "$(dirname "$0")/../.."
. test/integration/jwks-lib.sh

mkdir -p .jwks .keys
if [ -f .jwks/jwks.json ] && [ -f .keys/k1.pem ]; then
  echo "이미 있음: .jwks/jwks.json, .keys/k1.pem (새로 만들려면 make clean 후 다시 실행)"
  exit 0
fi
new_rsa_key .keys/k1.pem
chmod 600 .keys/k1.pem
printf '{"keys":[%s]}' "$(jwk_for .keys/k1.pem k1)" > .jwks/jwks.json
chmod 755 .jwks; chmod 644 .jwks/jwks.json
echo "만들었음: .jwks/jwks.json (공개키, kid=k1), .keys/k1.pem (개인키)"
