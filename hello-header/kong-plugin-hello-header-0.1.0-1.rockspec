package = "kong-plugin-hello-header"
version = "0.1.0-1"
source = {
  -- luarocks make 는 현재 디렉터리의 파일을 쓰므로 이 값으로 내려받지 않는다 (rockspec 필수 필드라 형식만 맞춘다).
  url = "file://./hello-header-src.tar.gz",
  dir = ".",
}
description = {
  summary = "Minimal example plugin: adds X-Hello request / X-Hello-Resp response headers",
  license = "Apache 2.0",
}
dependencies = {
  "lua ~> 5.1",
}
build = {
  type = "builtin",
  modules = {
    ["kong.plugins.hello-header.handler"] = "kong/plugins/hello-header/handler.lua",
    ["kong.plugins.hello-header.schema"]  = "kong/plugins/hello-header/schema.lua",
  },
}
