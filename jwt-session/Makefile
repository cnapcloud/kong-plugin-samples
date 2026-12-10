PLUGIN      := jwt-session
CLEAN_EXTRA := .jwks .keys
include ../common/common.mk

.PHONY: jwks

# 수동 확인용 테스트 JWKS(.jwks/)와 개인키(.keys/) 생성. docker compose up 전에 한 번 실행한다
jwks:
	./test/integration/gen-jwks.sh
