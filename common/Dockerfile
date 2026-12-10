# 세 플러그인이 함께 쓰는 Dockerfile. 플러그인 디렉터리에서 빌드 컨텍스트를 `.` 로 두고 호출한다.
#   docker build -f ../common/Dockerfile --build-arg PLUGIN=<이름> .
# (보통은 common.mk 의 make 타깃이 대신 호출한다.)
ARG KONG_VERSION=3.9.1

# ---- test: 단위테스트 (실패하면 docker build 가 중단되어 이미지가 만들어지지 않는다)
FROM kong:${KONG_VERSION} AS test
USER root
WORKDIR /src
# 순정 kong 이미지에는 luarocks 가 쓸 다운로더(curl)/unzip 이 없다
RUN apt-get update \
    && apt-get install -y --no-install-recommends curl unzip ca-certificates \
    && luarocks install luaunit
COPY kong ./kong
COPY test/unit ./test/unit
# 성공 시에만 마커 파일이 생긴다. final 스테이지가 이 파일을 COPY 하므로 test 통과가 선행 조건이 된다.
RUN luajit test/unit/test_handler.lua -o text \
    && touch /tmp/unit-tests.ok

# ---- build: rockspec 으로 설치 후 .rock 으로 패키징
FROM kong:${KONG_VERSION} AS build
ARG PLUGIN
USER root
WORKDIR /src
COPY kong ./kong
COPY kong-plugin-${PLUGIN}-*.rockspec ./
# luarocks pack 은 zip 이 필요하다
RUN apt-get update && apt-get install -y --no-install-recommends zip \
    && luarocks make kong-plugin-${PLUGIN}-*.rockspec \
    && luarocks pack kong-plugin-${PLUGIN} \
    && mkdir -p /out && mv ./*.rock /out/

# ---- final: .rock 설치만 한 Kong 이미지
FROM kong:${KONG_VERSION}
ARG PLUGIN
USER root
COPY --from=test /tmp/unit-tests.ok /tmp/unit-tests.ok
COPY --from=build /out/ /tmp/rocks/
RUN luarocks install /tmp/rocks/kong-plugin-${PLUGIN}-*.rock \
    && rm -rf /tmp/rocks /tmp/unit-tests.ok
ENV KONG_PLUGINS=bundled,${PLUGIN}
USER kong
