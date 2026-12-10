# 세 플러그인이 공유하는 make 타깃. 각 플러그인의 Makefile 이 include 한다.
#
#   PLUGIN := hello-header          # (필수) 플러그인 이름
#   CLEAN_EXTRA := .jwks .keys      # (선택) make clean 이 추가로 지울 것
#   include ../common/common.mk
#
# 바꿀 수 있는 값: KONG_VERSION, VERSION, IMAGE, ROCK_DIR  (예: make image KONG_VERSION=3.9.1)

ifndef PLUGIN
$(error PLUGIN 이 정의되지 않았습니다)
endif

COMMON_DIR   := $(patsubst %/,%,$(dir $(lastword $(MAKEFILE_LIST))))
KONG_VERSION ?= 3.9.1
VERSION      ?= 0.1.0
IMAGE        ?= $(PLUGIN)-kong:$(VERSION)
ROCK_DIR     ?= dist
CLEAN_EXTRA  ?=

DOCKER_BUILD = docker build -f $(COMMON_DIR)/Dockerfile \
  --build-arg PLUGIN=$(PLUGIN) --build-arg KONG_VERSION=$(KONG_VERSION)

.PHONY: test package image itest all clean

# 단위테스트만 (Dockerfile 의 test 스테이지)
test:
	$(DOCKER_BUILD) --target test -t $(PLUGIN)-test:local .

# .rock 산출물을 ./dist 로 꺼낸다
package:
	$(DOCKER_BUILD) --target build -t $(PLUGIN)-build:local .
	mkdir -p $(ROCK_DIR)
	cid=$$(docker create $(PLUGIN)-build:local) \
	  && docker cp $$cid:/out/. $(ROCK_DIR)/ ; rc=$$? ; docker rm $$cid >/dev/null ; exit $$rc
	@ls -l $(ROCK_DIR)

# 최종 이미지 (단위테스트 통과가 선행)
image:
	$(DOCKER_BUILD) -t $(IMAGE) .

# compose up -> test.sh -> down
itest:
	./test/integration/test.sh

all: test package image itest

clean:
	rm -rf $(ROCK_DIR) $(CLEAN_EXTRA)
	-docker compose down -v --remove-orphans
