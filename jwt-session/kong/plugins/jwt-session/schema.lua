local typedefs = require "kong.db.schema.typedefs"

return {
  name = "jwt-session",
  fields = {
    { consumer = typedefs.no_consumer },
    { protocols = typedefs.protocols_http },
    { config = {
        type = "record",
        fields = {
          -- HS256 토큰 검증용 공유 secret. 설정한 경우에만 HS256 을 받는다.
          { secret = { type = "string", encrypted = true } },
          -- RS256 토큰 검증용 JWKS URL. 설정한 경우에만 RS256 을 받는다.
          { jwks_uri = typedefs.url },
          -- JWKS 캐시 TTL (초)
          { jwks_cache_ttl = { type = "integer", default = 300, gt = 0 } },
          -- 모르는 kid 가 오면 JWKS 를 다시 가져오되, 이 간격(초) 안에서는 다시 가져오지 않는다.
          -- 임의의 kid 를 보내 IdP 로 요청이 쏟아지게 만드는 것을 막는다.
          { jwks_refresh_cooldown = { type = "integer", default = 30, gt = 0 } },
          -- 세션 쿠키 암호화/서명 secret
          { session_secret = { type = "string", required = true, encrypted = true } },
          { cookie_name = { type = "string", default = "jwt_session" } },
          -- 세션 수명(초)
          { session_ttl = { type = "integer", default = 300, gt = 0 } },
          -- 설정하면 최초 로그인 시 이 URL 을 Bearer 토큰으로 호출해 결과를 세션에 저장
          { userinfo_url = typedefs.url },
          -- userinfo / JWKS 호출 timeout (ms)
          { http_timeout = { type = "integer", default = 3000, gt = 0 } },
        },
        entity_checks = {
          { at_least_one_of = { "secret", "jwks_uri" } },
        },
      },
    },
  },
}
