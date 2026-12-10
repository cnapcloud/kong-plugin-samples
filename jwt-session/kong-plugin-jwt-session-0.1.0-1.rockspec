package = "kong-plugin-jwt-session"
version = "0.1.0-1"
source = {
  -- luarocks make 는 현재 디렉터리의 파일을 쓰므로 이 값으로 내려받지 않는다 (rockspec 필수 필드라 형식만 맞춘다).
  url = "file://./jwt-session-src.tar.gz",
  dir = ".",
}
description = {
  summary = "Example plugin: verifies a Bearer JWT once and keeps the identity in a session cookie",
  license = "Apache 2.0",
}
dependencies = {
  "lua ~> 5.1",
  -- 아래 세 라이브러리는 kong:3.9.1 이미지에 이미 같은 버전으로 번들되어 있어 적지 않는다.
  --   lua-resty-http    0.17.2
  --   lua-resty-session 4.0.5
  --   lua-resty-jwt     0.2.3
  -- 다른 Kong 버전에 올리거나 번들에 없다면 아래 줄을 추가한다.
  --   "lua-resty-http >= 0.17.2",
  --   "lua-resty-session >= 4.0.5",
  --   "lua-resty-jwt >= 0.2.3",
}
build = {
  type = "builtin",
  modules = {
    ["kong.plugins.jwt-session.handler"] = "kong/plugins/jwt-session/handler.lua",
    ["kong.plugins.jwt-session.schema"]  = "kong/plugins/jwt-session/schema.lua",
  },
}
