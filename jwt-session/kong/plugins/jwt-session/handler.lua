-- jwt-session: Bearer JWT 를 한 번 검증하고 세션 쿠키로 바꿔 주는 예제 플러그인.
--
--   lua-resty-jwt     Bearer 토큰의 서명(HS256 / RS256) 과 exp 검증
--   lua-resty-session 검증된 신원(identity)을 세션 쿠키에 저장
--   lua-resty-http    JWKS 가져오기, (옵션) userinfo_url 호출 결과를 세션에 병합
--   lua-resty-openssl JWKS 의 JWK 를 PEM 공개키로 변환 (lua-resty-jwt 는 PEM 만 받는다)
--
-- 위 라이브러리는 kong:3.9.1 이미지에 이미 번들되어 있어 rockspec 에 의존성으로 적지 않는다.
local jwt = require "resty.jwt"
local validators = require "resty.jwt-validators"
local resty_session = require "resty.session"
local http = require "resty.http"
local pkey = require "resty.openssl.pkey"
local cjson = require "cjson.safe"

local JwtSessionHandler = {
  PRIORITY = 1000,
  VERSION = "0.1.0",
}

-- 클라이언트가 보낸 값을 믿지 않도록, 신원 헤더는 항상 지운 뒤 우리가 만든 값으로만 채운다.
local IDENTITY_HEADERS = { "X-User-Sub", "X-User-Email", "X-Userinfo" }

local function unauthorized(message)
  return kong.response.exit(401, { message = message }, {
    ["WWW-Authenticate"] = 'Bearer realm="jwt-session"',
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
  if identity.userinfo then
    request.set_header("X-Userinfo", cjson.encode(identity.userinfo))
  end
end

local function bearer_token()
  local value = kong.request.get_header("authorization")
  return value and value:match("^[Bb]earer%s+(%S+)$")
end

-- GET <url> -> JSON 객체. 실패하면 nil, 사유.
local function get_json(conf, url, bearer)
  local httpc = http.new()
  httpc:set_timeout(conf.http_timeout)
  local headers = { Accept = "application/json" }
  if bearer then
    headers.Authorization = "Bearer " .. bearer
  end
  local res, err = httpc:request_uri(url, { method = "GET", headers = headers })
  if not res then
    return nil, "request to " .. url .. " failed: " .. tostring(err)
  end
  if res.status ~= 200 then
    return nil, url .. " returned " .. tostring(res.status)
  end
  local body = cjson.decode(res.body)
  if type(body) ~= "table" then
    return nil, url .. " did not return a JSON object"
  end
  return body
end

-- JWKS 를 가져와 kid -> PEM 공개키 표로 만든다. kong.cache 가 이 함수의 결과를 캐시한다.
-- 서명용 RSA 키만 받고, 변환에 실패한 키는 건너뛴다.
local function load_jwks(conf)
  local body, err = get_json(conf, conf.jwks_uri)
  if not body then
    return nil, err
  end
  local keys = {}
  for _, jwk in ipairs(body.keys or {}) do
    if type(jwk) == "table" and jwk.kty == "RSA" and jwk.kid and (jwk.use == nil or jwk.use == "sig") then
      local key = pkey.new(cjson.encode(jwk), { format = "JWK" })
      local pem = key and key:to_PEM("public")
      if pem then
        keys[jwk.kid] = pem
      else
        kong.log.warn("skipping unusable jwk, kid=", jwk.kid)
      end
    end
  end
  return { keys = keys, fetched_at = ngx.now() }
end

-- kid 에 해당하는 PEM 공개키를 돌려준다. 못 찾으면 nil, 사유.
local function find_pem(conf, kid)
  local cache_key = "jwt-session:jwks:" .. conf.jwks_uri
  local opts = { ttl = conf.jwks_cache_ttl }

  local jwks, err = kong.cache:get(cache_key, opts, load_jwks, conf)
  if not jwks then
    return nil, err
  end
  if jwks.keys[kid] then
    return jwks.keys[kid]
  end

  -- 모르는 kid: 키가 로테이션됐을 수 있으니 한 번 다시 가져온다. 단, 쿨다운 안에서는 하지 않는다.
  if ngx.now() - jwks.fetched_at < conf.jwks_refresh_cooldown then
    return nil, "unknown kid " .. kid
  end
  kong.cache:invalidate_local(cache_key)
  jwks, err = kong.cache:get(cache_key, opts, load_jwks, conf)
  if not jwks then
    return nil, err
  end
  if not jwks.keys[kid] then
    return nil, "unknown kid " .. kid
  end
  return jwks.keys[kid]
end

-- 서명과 exp 를 검증하고 payload 를 돌려준다. 실패하면 nil, 사유.
-- alg 와 키 종류를 묶어 둔다: HS256 은 conf.secret 으로만, RS256 은 JWKS 로만 검증한다.
-- (RS256 공개키를 HS256 secret 으로 쓰는 alg confusion 공격을 막는다)
local function verify_token(conf, token)
  local obj = jwt:load_jwt(token)
  if not obj.valid then
    return nil, obj.reason or "malformed token"
  end
  local header = obj.header or {}
  -- 토큰이 스스로 키를 가져오게 하는 헤더는 받지 않는다
  if header.x5c or header.x5u or header.jku or header.jwk then
    return nil, "embedded key material is not allowed"
  end

  local key, err
  if header.alg == "HS256" and conf.secret then
    key = conf.secret
  elseif header.alg == "RS256" and conf.jwks_uri then
    if not header.kid then
      return nil, "missing kid"
    end
    key, err = find_pem(conf, header.kid)
    if not key then
      return nil, err
    end
  else
    return nil, "unsupported alg " .. tostring(header.alg)
  end

  local result = jwt:verify_jwt_obj(key, obj, {
    exp = validators.required(validators.is_not_expired()),
  })
  if not result.verified then
    return nil, result.reason or "invalid token"
  end
  return result.payload
end

function JwtSessionHandler:access(conf)
  local session, _, exists = resty_session.open({
    secret = conf.session_secret,
    cookie_name = conf.cookie_name,
    -- 세션 수명은 session_ttl 하나로 고정한다 (idling 은 끈다)
    idling_timeout = 0,
    rolling_timeout = conf.session_ttl,
    absolute_timeout = conf.session_ttl,
  })

  -- 1) 유효한 세션이 있으면 JWT 검증 없이 통과
  if exists then
    local identity = session:get("identity")
    if identity and identity.sub then
      return apply_identity(identity)
    end
  end

  -- 2) 세션이 없으면 Bearer JWT 가 필요
  local token = bearer_token()
  if not token then
    return unauthorized("missing session or bearer token")
  end

  local claims, reason = verify_token(conf, token)
  if not claims then
    kong.log.notice("jwt rejected: ", reason)
    return unauthorized("invalid token")
  end
  if not claims.sub then
    return unauthorized("token has no sub claim")
  end

  local identity = { sub = claims.sub, email = claims.email }

  -- 3) (옵션) userinfo 병합
  if conf.userinfo_url then
    local userinfo, err = get_json(conf, conf.userinfo_url, token)
    if not userinfo then
      kong.log.err("userinfo: ", err)
      return unauthorized("userinfo lookup failed")
    end
    identity.userinfo = userinfo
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

return JwtSessionHandler
