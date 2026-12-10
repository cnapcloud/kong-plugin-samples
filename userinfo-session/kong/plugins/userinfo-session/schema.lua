local typedefs = require "kong.db.schema.typedefs"

return {
  name = "userinfo-session",
  fields = {
    { consumer = typedefs.no_consumer },
    { protocols = typedefs.protocols_http },
    { config = {
        type = "record",
        fields = {
          -- Bearer 토큰을 확인할 IdP 의 userinfo 엔드포인트. 200 + {"sub": ...} JSON 을 돌려줘야 한다.
          { userinfo_url = typedefs.url { required = true } },
          -- 세션 쿠키 암호화/서명 secret
          { session_secret = { type = "string", required = true, encrypted = true } },
          { cookie_name = { type = "string", default = "userinfo_session" } },
          -- 세션 수명(초)
          { session_ttl = { type = "integer", default = 300, gt = 0 } },
          -- userinfo 호출 timeout (ms)
          { http_timeout = { type = "integer", default = 3000, gt = 0 } },
          -- userinfo 가 https 일 때 서버 인증서 검증 여부
          { ssl_verify = { type = "boolean", default = true } },
        },
      },
    },
  },
}
