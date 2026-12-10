-- 단위테스트: Kong/OpenResty 없이 luaunit + mock 으로 handler 를 검증한다.
-- resty.jwt / resty.session / resty.http / resty.openssl.pkey / cjson.safe, kong PDK, ngx 를 전부 mock 한다.
-- 실제 라이브러리와의 연동(JWK -> PEM 변환, RS256 검증 등)은 통합테스트가 검증한다.
package.path = "./?.lua;" .. package.path

local lu = require("luaunit")

local MOCKED = { "resty.jwt", "resty.jwt-validators", "resty.session", "resty.http", "resty.openssl.pkey",
                 "cjson.safe", "kong.plugins.jwt-session.handler" }

TestJwtSession = {}

local JWKS_URI = "http://idp/jwks.json"

local CONF_HS = {
  secret = "s3cret",
  session_secret = "sess-secret",
  cookie_name = "jwt_session",
  session_ttl = 300,
  http_timeout = 3000,
}

local CONF_RS = {
  jwks_uri = JWKS_URI,
  jwks_cache_ttl = 300,
  jwks_refresh_cooldown = 30,
  session_secret = "sess-secret",
  cookie_name = "jwt_session",
  session_ttl = 300,
  http_timeout = 3000,
}

local function copy(t) local c = {} for k, v in pairs(t) do c[k] = v end return c end

function TestJwtSession:setUp()
  self.saved = { kong = _G.kong, ngx = _G.ngx, loaded = {} }
  for _, name in ipairs(MOCKED) do
    self.saved.loaded[name] = package.loaded[name]
    package.loaded[name] = nil
  end

  -- 시나리오를 바꾸는 손잡이들 (luaunit 은 테스트 간에 필드가 남을 수 있어 매번 초기화한다)
  self.authorization = nil
  self.token_valid = true
  self.jwt_header = { alg = "HS256" }
  self.jwt_payload = { sub = "alice", email = "a@x.io" }
  self.verify_result = { verified = true }
  self.session_exists = false
  self.session_identity = nil
  self.save_ok = true
  self.now = 1000
  -- URL 별 http 응답. 값은 { status=, body= } 또는 { err= }
  self.http_by_url = {
    ["http://idp/userinfo"] = { status = 200, body = '{"ok":true}' },
    [JWKS_URI] = { status = 200, body = "JWKS" },
  }
  -- cjson.decode 가 돌려줄 값
  self.decoded = {
    ['{"ok":true}'] = { ok = true },
    JWKS = { keys = { { kty = "RSA", kid = "k1" }, { kty = "EC", kid = "e1" },
                      { kty = "RSA", kid = "enc1", use = "enc" }, { kty = "RSA", kid = "bad" } } },
  }

  -- 호출 기록
  self.req_headers, self.cleared = {}, {}
  self.exit = nil
  self.session_set = nil
  self.session_saved = false
  self.verify_calls = 0
  self.verified_key = nil
  self.http_calls = {}
  self.open_opts = nil
  self.cache_store = {}
  self.invalidated = {}
  local t = self

  package.loaded["resty.jwt"] = {
    load_jwt = function(_, token)
      t.loaded_token = token
      return { valid = t.token_valid, reason = "malformed", header = t.jwt_header, payload = t.jwt_payload }
    end,
    verify_jwt_obj = function(_, key, obj, spec)
      t.verify_calls = t.verify_calls + 1
      t.verified_key, t.verify_spec = key, spec
      local r = t.verify_result
      return { verified = r.verified, reason = r.reason, header = obj.header, payload = obj.payload }
    end,
  }
  package.loaded["resty.jwt-validators"] = {
    required = function(f) return { required = f } end,
    is_not_expired = function() return "is_not_expired" end,
  }
  package.loaded["resty.openssl.pkey"] = {
    -- cjson.encode(jwk) 결과가 "JWK:<kid>" 로 오고, kid 가 "bad" 면 변환 실패를 흉내낸다
    new = function(str, opts)
      t.pkey_opts = opts
      local kid = str:match("^JWK:(.+)$")
      if not kid or kid == "bad" then return nil, "bad jwk" end
      return { to_PEM = function(_, which) return "PEM(" .. kid .. "," .. which .. ")" end }
    end,
  }
  package.loaded["resty.session"] = {
    open = function(opts)
      t.open_opts = opts
      local session = {
        get = function(_, key) if key == "identity" then return t.session_identity end end,
        set = function(_, key, value) t.session_set = { key = key, value = value } end,
        save = function()
          t.session_saved = true
          if t.save_ok then return true end
          return nil, "boom"
        end,
      }
      return session, nil, t.session_exists
    end,
  }
  package.loaded["resty.http"] = {
    new = function()
      return {
        set_timeout = function(_, ms) t.http_timeout = ms end,
        request_uri = function(_, url, opts)
          t.http_calls[#t.http_calls + 1] = { url = url, opts = opts }
          local r = t.http_by_url[url]
          if r.err then return nil, r.err end
          return r
        end,
      }
    end,
  }
  package.loaded["cjson.safe"] = {
    decode = function(s) return t.decoded[s] end,
    encode = function(v)
      if v.kid then return "JWK:" .. v.kid end
      return "ENC(" .. tostring(v.ok) .. ")"
    end,
  }

  _G.ngx = { now = function() return t.now end }
  _G.kong = {
    request = { get_header = function(name) if name == "authorization" then return t.authorization end end },
    service = { request = {
      set_header = function(k, v) t.req_headers[k] = v end,
      clear_header = function(k) t.cleared[#t.cleared + 1] = k end,
    } },
    response = { exit = function(status, body, headers) t.exit = { status = status, body = body, headers = headers } end },
    log = { notice = function() end, err = function() end, warn = function() end },
    -- 최소한의 kong.cache: 미스일 때만 callback 을 부르고, nil 은 캐시하지 않는다
    cache = {
      get = function(_, key, opts, cb, ...)
        t.cache_opts = opts
        if t.cache_store[key] then return t.cache_store[key] end
        local v, err = cb(...)
        if v then t.cache_store[key] = v end
        return v, err
      end,
      invalidate_local = function(_, key)
        t.invalidated[#t.invalidated + 1] = key
        t.cache_store[key] = nil
      end,
    },
  }
  self.handler = require("kong.plugins.jwt-session.handler")
end

function TestJwtSession:tearDown()
  _G.kong, _G.ngx = self.saved.kong, self.saved.ngx
  for _, name in ipairs(MOCKED) do package.loaded[name] = self.saved.loaded[name] end
end

local function jwks_fetches(self)
  local n = 0
  for _, c in ipairs(self.http_calls) do if c.url == JWKS_URI then n = n + 1 end end
  return n
end

-- ---------------------------------------------------------------- 공통 / HS256

function TestJwtSession:test_no_session_no_token_is_401()
  self.handler:access(CONF_HS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertStrContains(self.exit.headers["WWW-Authenticate"], "Bearer")
  lu.assertEquals(self.verify_calls, 0)
  lu.assertFalse(self.session_saved)
end

function TestJwtSession:test_non_bearer_authorization_is_401()
  self.authorization = "Basic abc"
  self.handler:access(CONF_HS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(self.verify_calls, 0)
end

function TestJwtSession:test_malformed_token_is_401()
  self.authorization = "Bearer tok"
  self.token_valid = false
  self.handler:access(CONF_HS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(self.verify_calls, 0)
end

function TestJwtSession:test_invalid_signature_is_401_and_no_session()
  self.authorization = "Bearer tok"
  self.verify_result = { verified = false, reason = "signature mismatch" }
  self.handler:access(CONF_HS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertFalse(self.session_saved)
  lu.assertNil(self.req_headers["X-User-Sub"])
end

function TestJwtSession:test_hs512_is_rejected()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "HS512" }
  self.handler:access(CONF_HS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(self.verify_calls, 0)
  lu.assertFalse(self.session_saved)
end

function TestJwtSession:test_alg_none_is_rejected()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "none" }
  self.handler:access(CONF_HS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(self.verify_calls, 0)
end

function TestJwtSession:test_token_without_sub_is_401()
  self.authorization = "Bearer tok"
  self.jwt_payload = { email = "a@x.io" }
  self.handler:access(CONF_HS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertFalse(self.session_saved)
end

function TestJwtSession:test_valid_hs256_token_saves_session_and_sets_headers()
  self.authorization = "Bearer tok"
  self.handler:access(CONF_HS)
  lu.assertNil(self.exit)
  -- HS256 은 conf.secret 으로 검증하고 exp 를 필수로 요구한다
  lu.assertEquals(self.loaded_token, "tok")
  lu.assertEquals(self.verified_key, "s3cret")
  lu.assertNotNil(self.verify_spec.exp)
  -- 세션 저장
  lu.assertTrue(self.session_saved)
  lu.assertEquals(self.session_set.key, "identity")
  lu.assertEquals(self.session_set.value, { sub = "alice", email = "a@x.io" })
  -- 세션 옵션: secret / 쿠키 이름 / ttl
  lu.assertEquals(self.open_opts.secret, "sess-secret")
  lu.assertEquals(self.open_opts.cookie_name, "jwt_session")
  lu.assertEquals(self.open_opts.rolling_timeout, 300)
  lu.assertEquals(self.open_opts.absolute_timeout, 300)
  lu.assertEquals(self.open_opts.idling_timeout, 0)
  -- backend 로 가는 헤더
  lu.assertEquals(self.req_headers["X-User-Sub"], "alice")
  lu.assertEquals(self.req_headers["X-User-Email"], "a@x.io")
  lu.assertEquals(#self.http_calls, 0)
end

function TestJwtSession:test_existing_session_skips_jwt_verification()
  self.session_exists = true
  self.session_identity = { sub = "bob", email = "b@x.io" }
  self.handler:access(CONF_HS)
  lu.assertNil(self.exit)
  lu.assertEquals(self.verify_calls, 0)
  lu.assertFalse(self.session_saved)
  lu.assertEquals(self.req_headers["X-User-Sub"], "bob")
  lu.assertEquals(self.req_headers["X-User-Email"], "b@x.io")
end

function TestJwtSession:test_session_without_identity_falls_back_to_token()
  self.session_exists = true
  self.session_identity = nil
  self.handler:access(CONF_HS)
  lu.assertEquals(self.exit.status, 401)
end

function TestJwtSession:test_identity_headers_from_client_are_cleared()
  self.session_exists = true
  self.session_identity = { sub = "bob" }  -- email 없음
  self.handler:access(CONF_HS)
  local cleared = {}
  for _, k in ipairs(self.cleared) do cleared[k] = true end
  lu.assertTrue(cleared["X-User-Sub"])
  lu.assertTrue(cleared["X-User-Email"])
  lu.assertTrue(cleared["X-Userinfo"])
  lu.assertNil(self.req_headers["X-User-Email"])
end

function TestJwtSession:test_session_save_failure_is_500()
  self.authorization = "Bearer tok"
  self.save_ok = false
  self.handler:access(CONF_HS)
  lu.assertEquals(self.exit.status, 500)
end

-- ---------------------------------------------------------------- userinfo

function TestJwtSession:test_userinfo_is_fetched_with_bearer_and_stored()
  self.authorization = "Bearer tok"
  local conf = copy(CONF_HS)
  conf.userinfo_url = "http://idp/userinfo"
  self.handler:access(conf)
  lu.assertNil(self.exit)
  lu.assertEquals(#self.http_calls, 1)
  lu.assertEquals(self.http_calls[1].url, "http://idp/userinfo")
  lu.assertEquals(self.http_calls[1].opts.headers.Authorization, "Bearer tok")
  lu.assertEquals(self.http_timeout, 3000)
  lu.assertEquals(self.session_set.value.userinfo, { ok = true })
  lu.assertEquals(self.req_headers["X-Userinfo"], "ENC(true)")
end

function TestJwtSession:test_userinfo_non_200_is_401_and_no_session()
  self.authorization = "Bearer tok"
  self.http_by_url["http://idp/userinfo"] = { status = 500, body = "" }
  local conf = copy(CONF_HS)
  conf.userinfo_url = "http://idp/userinfo"
  self.handler:access(conf)
  lu.assertEquals(self.exit.status, 401)
  lu.assertFalse(self.session_saved)
end

function TestJwtSession:test_userinfo_connection_error_is_401()
  self.authorization = "Bearer tok"
  self.http_by_url["http://idp/userinfo"] = { err = "connection refused" }
  local conf = copy(CONF_HS)
  conf.userinfo_url = "http://idp/userinfo"
  self.handler:access(conf)
  lu.assertEquals(self.exit.status, 401)
  lu.assertFalse(self.session_saved)
end

-- ---------------------------------------------------------------- RS256 / JWKS

function TestJwtSession:test_valid_rs256_token_is_verified_with_jwks_key()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "RS256", kid = "k1" }
  self.handler:access(CONF_RS)
  lu.assertNil(self.exit)
  -- JWK 는 "JWK" 형식으로 읽고 PEM 공개키로 바꿔 jwt 검증에 넘긴다
  lu.assertEquals(self.pkey_opts, { format = "JWK" })
  lu.assertEquals(self.verified_key, "PEM(k1,public)")
  lu.assertNotNil(self.verify_spec.exp)
  lu.assertEquals(self.cache_opts.ttl, 300)
  lu.assertEquals(self.req_headers["X-User-Sub"], "alice")
  lu.assertTrue(self.session_saved)
end

function TestJwtSession:test_jwks_is_cached_across_requests()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "RS256", kid = "k1" }
  self.handler:access(CONF_RS)
  self.handler:access(CONF_RS)
  lu.assertEquals(jwks_fetches(self), 1)
  lu.assertEquals(self.verify_calls, 2)
end

function TestJwtSession:test_jwks_skips_non_rsa_encryption_and_unconvertible_keys()
  self.authorization = "Bearer tok"
  -- k1 만 usable. e1(EC) / enc1(use=enc) / bad(변환 실패) 는 표에 없어야 한다
  for _, kid in ipairs({ "e1", "enc1", "bad" }) do
    self.exit = nil
    self.jwt_header = { alg = "RS256", kid = kid }
    self.now = self.now + 100  -- 쿨다운(30초)이 지나 다시 가져오더라도
    self.handler:access(CONF_RS)
    lu.assertEquals(self.exit.status, 401, "kid " .. kid)
  end
  lu.assertEquals(self.verify_calls, 0)
end

function TestJwtSession:test_rs256_without_kid_is_401()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "RS256" }
  self.handler:access(CONF_RS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(self.verify_calls, 0)
  lu.assertEquals(jwks_fetches(self), 0)
end

function TestJwtSession:test_rs256_token_is_rejected_when_only_secret_is_configured()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "RS256", kid = "k1" }
  self.handler:access(CONF_HS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(self.verify_calls, 0)
  lu.assertEquals(#self.http_calls, 0)
end

function TestJwtSession:test_hs256_token_is_rejected_when_only_jwks_is_configured()
  -- alg confusion: 공개키(PEM)를 HS256 secret 으로 써서 만든 토큰을 받아주면 안 된다
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "HS256", kid = "k1" }
  self.handler:access(CONF_RS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(self.verify_calls, 0)
  lu.assertFalse(self.session_saved)
end

function TestJwtSession:test_both_hs256_and_rs256_work_when_both_are_configured()
  local conf = copy(CONF_RS)
  conf.secret = "s3cret"
  self.authorization = "Bearer tok"

  self.jwt_header = { alg = "HS256" }
  self.handler:access(conf)
  lu.assertNil(self.exit)
  lu.assertEquals(self.verified_key, "s3cret")

  self.jwt_header = { alg = "RS256", kid = "k1" }
  self.handler:access(conf)
  lu.assertNil(self.exit)
  lu.assertEquals(self.verified_key, "PEM(k1,public)")
end

function TestJwtSession:test_token_embedded_key_material_is_rejected()
  self.authorization = "Bearer tok"
  for _, field in ipairs({ "x5c", "x5u", "jku", "jwk" }) do
    self.exit = nil
    self.jwt_header = { alg = "RS256", kid = "k1", [field] = "attacker-controlled" }
    self.handler:access(CONF_RS)
    lu.assertEquals(self.exit.status, 401, field)
  end
  lu.assertEquals(self.verify_calls, 0)
  lu.assertEquals(jwks_fetches(self), 0)
end

function TestJwtSession:test_rs256_bad_signature_is_401()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "RS256", kid = "k1" }
  self.verify_result = { verified = false, reason = "Verification failed" }
  self.handler:access(CONF_RS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertFalse(self.session_saved)
end

function TestJwtSession:test_jwks_fetch_failure_is_401()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "RS256", kid = "k1" }
  self.http_by_url[JWKS_URI] = { status = 503, body = "" }
  self.handler:access(CONF_RS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(self.verify_calls, 0)
end

function TestJwtSession:test_unknown_kid_within_cooldown_does_not_refetch()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "RS256", kid = "k1" }
  self.handler:access(CONF_RS)          -- JWKS 를 처음 가져온다 (fetched_at = 1000)
  self.exit = nil

  self.jwt_header = { alg = "RS256", kid = "unknown" }
  self.now = 1010                       -- 쿨다운 30초 안
  self.handler:access(CONF_RS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(jwks_fetches(self), 1)
  lu.assertEquals(#self.invalidated, 0)
end

function TestJwtSession:test_unknown_kid_after_cooldown_refetches_and_picks_up_rotated_key()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "RS256", kid = "k1" }
  self.handler:access(CONF_RS)
  self.exit = nil

  -- IdP 가 키를 로테이션했다: 새 JWKS 에 k2 가 생겼다
  self.decoded.JWKS = { keys = { { kty = "RSA", kid = "k1" }, { kty = "RSA", kid = "k2" } } }
  self.jwt_header = { alg = "RS256", kid = "k2" }
  self.now = 1031                       -- 쿨다운 경과
  self.handler:access(CONF_RS)
  lu.assertNil(self.exit)
  lu.assertEquals(jwks_fetches(self), 2)
  lu.assertEquals(#self.invalidated, 1)
  lu.assertEquals(self.verified_key, "PEM(k2,public)")
end

function TestJwtSession:test_unknown_kid_after_cooldown_still_unknown_is_401()
  self.authorization = "Bearer tok"
  self.jwt_header = { alg = "RS256", kid = "k1" }
  self.handler:access(CONF_RS)
  self.exit = nil

  self.jwt_header = { alg = "RS256", kid = "nope" }
  self.now = 1031
  self.handler:access(CONF_RS)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(jwks_fetches(self), 2)
end

function TestJwtSession:test_existing_session_skips_jwks_lookup()
  self.session_exists = true
  self.session_identity = { sub = "bob" }
  self.handler:access(CONF_RS)
  lu.assertNil(self.exit)
  lu.assertEquals(#self.http_calls, 0)
end

function TestJwtSession:test_priority_and_version()
  lu.assertEquals(self.handler.PRIORITY, 1000)
  lu.assertEquals(self.handler.VERSION, "0.1.0")
end

-- ---------------------------------------------------------------- schema

-- schema.lua 는 kong.db.schema.typedefs 를 require 하므로 stub 으로 대체해 읽는다.
local function load_config_schema()
  local saved = package.loaded["kong.db.schema.typedefs"]
  package.loaded["kong.db.schema.typedefs"] = { no_consumer = {}, protocols_http = {}, url = { type = "string" } }
  package.loaded["kong.plugins.jwt-session.schema"] = nil
  local schema = require("kong.plugins.jwt-session.schema")
  package.loaded["kong.db.schema.typedefs"] = saved
  package.loaded["kong.plugins.jwt-session.schema"] = nil
  for _, field in ipairs(schema.fields) do
    if field.config then
      local by_name = {}
      for _, f in ipairs(field.config.fields) do
        for name, def in pairs(f) do by_name[name] = def end
      end
      return by_name, field.config.entity_checks
    end
  end
end

function TestJwtSession:test_schema_defaults_and_required()
  local f = load_config_schema()
  lu.assertTrue(f.session_secret.required)
  -- secret 과 jwks_uri 는 각각 선택이다 (둘 중 하나는 entity_checks 로 강제)
  lu.assertNil(f.secret.required)
  lu.assertNil(f.jwks_uri.required)
  lu.assertEquals(f.cookie_name.default, "jwt_session")
  lu.assertEquals(f.session_ttl.default, 300)
  lu.assertEquals(f.http_timeout.default, 3000)
  lu.assertEquals(f.jwks_cache_ttl.default, 300)
  lu.assertEquals(f.jwks_refresh_cooldown.default, 30)
  lu.assertNotNil(f.userinfo_url)
  lu.assertNil(f.userinfo_url.default)
end

function TestJwtSession:test_schema_requires_secret_or_jwks_uri()
  local _, checks = load_config_schema()
  lu.assertEquals(checks, { { at_least_one_of = { "secret", "jwks_uri" } } })
end

os.exit(lu.LuaUnit.run())
