-- userinfo-session: 불투명(opaque) Bearer 토큰을 IdP 의 userinfo 엔드포인트로 확인하고,
-- 확인된 신원을 세션 쿠키에 저장해 이후 요청은 IdP 를 다시 부르지 않고 통과시키는 예제 플러그인.
--
--   lua-resty-http    userinfo_url 호출 (토큰 확인)
--   lua-resty-session 확인된 신원(identity)을 암호화된 쿠키 세션에 저장
--
-- 두 라이브러리는 kong:3.9.1 이미지에 이미 번들되어 있어 rockspec 에 의존성으로 적지 않는다.
-- (JWT 와 달리 토큰 자체를 검증하지 않는다. 토큰이 유효한지는 IdP 만 안다.)
local resty_session = require "resty.session"
local http = require "resty.http"
local cjson = require "cjson.safe"

local UserinfoSessionHandler = {
  PRIORITY = 1000,
  VERSION = "0.1.0",
}

-- 클라이언트가 보낸 값을 믿지 않도록, 신원 헤더는 항상 지운 뒤 우리가 만든 값으로만 채운다.
local IDENTITY_HEADERS = { "X-User-Sub", "X-User-Email" }

local function unauthorized(message)
  return kong.response.exit(401, { message = message }, {
    ["WWW-Authenticate"] = 'Bearer realm="userinfo-session"',
  })
end

local function apply_identity(identity)
  local request = kong.service.request
  for _, name in ipairs(IDENTITY_HEADERS) do
    request.clear_header(name)
  end
  request.set_header("X-User-Sub", identity.sub)
  if identity.email then
    request.set_header("X-User-Email", identity.email)
  end
end

local function bearer_token()
  local value = kong.request.get_header("authorization")
  return value and value:match("^[Bb]earer%s+(%S+)$")
end

-- 토큰을 userinfo_url 로 확인한다.
-- 성공하면 identity 를, 실패하면 nil, HTTP 상태, 사유를 돌려준다.
--   IdP 가 401/403         -> 토큰이 틀렸다: 클라이언트에 401
--   연결 실패 / 그 밖의 상태 -> IdP 문제: 클라이언트 잘못이 아니므로 503
--   200 인데 sub 가 없음     -> IdP 응답이 이상하다: 502
local function lookup(conf, token)
  local httpc = http.new()
  httpc:set_timeout(conf.http_timeout)
  local res, err = httpc:request_uri(conf.userinfo_url, {
    method = "GET",
    ssl_verify = conf.ssl_verify,
    headers = { Authorization = "Bearer " .. token, Accept = "application/json" },
  })
  if not res then
    return nil, 503, "userinfo request failed: " .. tostring(err)
  end
  if res.status == 401 or res.status == 403 then
    return nil, 401, "userinfo returned " .. res.status
  end
  if res.status ~= 200 then
    return nil, 503, "userinfo returned " .. tostring(res.status)
  end

  local body = cjson.decode(res.body)
  if type(body) ~= "table" or type(body.sub) ~= "string" or body.sub == "" then
    return nil, 502, "userinfo response has no sub"
  end
  return { sub = body.sub, email = type(body.email) == "string" and body.email or nil }
end

function UserinfoSessionHandler:access(conf)
  local session, _, exists = resty_session.open({
    secret = conf.session_secret,
    cookie_name = conf.cookie_name,
    -- 세션 수명은 session_ttl 하나로 고정한다 (idling 은 끈다)
    idling_timeout = 0,
    rolling_timeout = conf.session_ttl,
    absolute_timeout = conf.session_ttl,
  })

  -- 1) 유효한 세션이 있으면 IdP 를 부르지 않고 통과
  if exists then
    local identity = session:get("identity")
    if identity and identity.sub then
      return apply_identity(identity)
    end
  end

  -- 2) 세션이 없으면 Bearer 토큰이 필요
  local token = bearer_token()
  if not token then
    return unauthorized("missing session or bearer token")
  end

  -- 3) IdP 에 토큰 확인
  local identity, status, reason = lookup(conf, token)
  if not identity then
    if status == 401 then
      kong.log.notice("userinfo rejected: ", reason)
      return unauthorized("invalid token")
    end
    kong.log.err("userinfo failed: ", reason)
    return kong.response.exit(status, { message = "identity provider error" })
  end

  -- 4) 세션 저장 -> Set-Cookie 발급
  session:set("identity", identity)
  local ok, err = session:save()
  if not ok then
    kong.log.err("session save failed: ", err)
    return kong.response.exit(500, { message = "session error" })
  end

  return apply_identity(identity)
end

return UserinfoSessionHandler
