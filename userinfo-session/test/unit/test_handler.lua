-- 단위테스트: Kong/OpenResty 없이 luaunit + mock 으로 handler 를 검증한다.
-- resty.session / resty.http / cjson.safe 와 kong PDK 를 전부 mock 한다.
-- 실제 라이브러리와의 연동은 통합테스트가 검증한다.
package.path = "./?.lua;" .. package.path

local lu = require("luaunit")

local MOCKED = { "resty.session", "resty.http", "cjson.safe", "kong.plugins.userinfo-session.handler" }

TestUserinfoSession = {}

local CONF = {
  userinfo_url = "http://idp/userinfo",
  session_secret = "sess-secret",
  cookie_name = "userinfo_session",
  session_ttl = 300,
  http_timeout = 3000,
  ssl_verify = true,
}

local function copy(t) local c = {} for k, v in pairs(t) do c[k] = v end return c end

function TestUserinfoSession:setUp()
  self.saved = { kong = _G.kong, loaded = {} }
  for _, name in ipairs(MOCKED) do
    self.saved.loaded[name] = package.loaded[name]
    package.loaded[name] = nil
  end

  -- 시나리오를 바꾸는 손잡이들 (luaunit 은 테스트 간에 필드가 남을 수 있어 매번 초기화한다)
  self.authorization = nil
  self.session_exists = false
  self.session_identity = nil
  self.save_ok = true
  self.http_result = { status = 200, body = "BODY" }   -- { status=, body= } 또는 { err= }
  self.decoded = { BODY = { sub = "alice", email = "a@x.io" } }

  -- 호출 기록
  self.req_headers, self.cleared = {}, {}
  self.exit = nil
  self.session_set = nil
  self.session_saved = false
  self.http_calls = {}
  self.http_timeout = nil
  self.open_opts = nil
  local t = self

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
          if t.http_result.err then return nil, t.http_result.err end
          return t.http_result
        end,
      }
    end,
  }
  package.loaded["cjson.safe"] = {
    decode = function(s) return t.decoded[s] end,
  }

  _G.kong = {
    request = { get_header = function(name) if name == "authorization" then return t.authorization end end },
    service = { request = {
      set_header = function(k, v) t.req_headers[k] = v end,
      clear_header = function(k) t.cleared[#t.cleared + 1] = k end,
    } },
    response = { exit = function(status, body, headers) t.exit = { status = status, body = body, headers = headers } end },
    log = { notice = function() end, err = function() end },
  }
  self.handler = require("kong.plugins.userinfo-session.handler")
end

function TestUserinfoSession:tearDown()
  _G.kong = self.saved.kong
  for _, name in ipairs(MOCKED) do package.loaded[name] = self.saved.loaded[name] end
end

-- ---------------------------------------------------------------- 토큰 없음

function TestUserinfoSession:test_no_session_no_token_is_401()
  self.handler:access(CONF)
  lu.assertEquals(self.exit.status, 401)
  lu.assertStrContains(self.exit.headers["WWW-Authenticate"], "Bearer")
  lu.assertEquals(#self.http_calls, 0)
  lu.assertFalse(self.session_saved)
end

function TestUserinfoSession:test_non_bearer_authorization_is_401()
  self.authorization = "Basic abc"
  self.handler:access(CONF)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(#self.http_calls, 0)
end

-- ---------------------------------------------------------------- userinfo 확인

function TestUserinfoSession:test_valid_token_checks_idp_saves_session_and_sets_headers()
  self.authorization = "Bearer token-alice"
  self.handler:access(CONF)
  lu.assertNil(self.exit)
  -- IdP 호출: URL / Bearer / timeout / ssl_verify
  lu.assertEquals(#self.http_calls, 1)
  lu.assertEquals(self.http_calls[1].url, "http://idp/userinfo")
  lu.assertEquals(self.http_calls[1].opts.method, "GET")
  lu.assertEquals(self.http_calls[1].opts.headers.Authorization, "Bearer token-alice")
  lu.assertTrue(self.http_calls[1].opts.ssl_verify)
  lu.assertEquals(self.http_timeout, 3000)
  -- 세션 저장
  lu.assertTrue(self.session_saved)
  lu.assertEquals(self.session_set.key, "identity")
  lu.assertEquals(self.session_set.value, { sub = "alice", email = "a@x.io" })
  -- 세션 옵션: secret / 쿠키 이름 / ttl
  lu.assertEquals(self.open_opts.secret, "sess-secret")
  lu.assertEquals(self.open_opts.cookie_name, "userinfo_session")
  lu.assertEquals(self.open_opts.rolling_timeout, 300)
  lu.assertEquals(self.open_opts.absolute_timeout, 300)
  lu.assertEquals(self.open_opts.idling_timeout, 0)
  -- backend 로 가는 헤더
  lu.assertEquals(self.req_headers["X-User-Sub"], "alice")
  lu.assertEquals(self.req_headers["X-User-Email"], "a@x.io")
end

function TestUserinfoSession:test_ssl_verify_setting_is_passed_through()
  self.authorization = "Bearer t"
  local conf = copy(CONF)
  conf.ssl_verify = false
  self.handler:access(conf)
  lu.assertFalse(self.http_calls[1].opts.ssl_verify)
end

function TestUserinfoSession:test_email_is_optional()
  self.authorization = "Bearer t"
  self.decoded.BODY = { sub = "bob" }
  self.handler:access(CONF)
  lu.assertNil(self.exit)
  lu.assertEquals(self.session_set.value, { sub = "bob" })
  lu.assertEquals(self.req_headers["X-User-Sub"], "bob")
  lu.assertNil(self.req_headers["X-User-Email"])
end

function TestUserinfoSession:test_non_string_email_is_ignored()
  self.authorization = "Bearer t"
  self.decoded.BODY = { sub = "bob", email = { "x" } }
  self.handler:access(CONF)
  lu.assertNil(self.exit)
  lu.assertNil(self.req_headers["X-User-Email"])
end

function TestUserinfoSession:test_idp_401_and_403_are_401_and_no_session()
  self.authorization = "Bearer bad"
  for _, status in ipairs({ 401, 403 }) do
    self.exit = nil
    self.http_result = { status = status, body = "" }
    self.handler:access(CONF)
    lu.assertEquals(self.exit.status, 401, "idp " .. status)
  end
  lu.assertFalse(self.session_saved)
  lu.assertNil(self.req_headers["X-User-Sub"])
end

function TestUserinfoSession:test_idp_5xx_is_503_not_401()
  self.authorization = "Bearer t"
  self.http_result = { status = 500, body = "" }
  self.handler:access(CONF)
  lu.assertEquals(self.exit.status, 503)
  lu.assertNil(self.exit.headers)   -- 클라이언트 잘못이 아니므로 WWW-Authenticate 를 붙이지 않는다
  lu.assertFalse(self.session_saved)
end

function TestUserinfoSession:test_idp_connection_error_is_503()
  self.authorization = "Bearer t"
  self.http_result = { err = "connection refused" }
  self.handler:access(CONF)
  lu.assertEquals(self.exit.status, 503)
  lu.assertFalse(self.session_saved)
end

function TestUserinfoSession:test_response_without_sub_is_502()
  self.authorization = "Bearer t"
  for _, body in ipairs({ { email = "x@x.io" }, { sub = "" }, { sub = 42 } }) do
    self.exit = nil
    self.decoded.BODY = body
    self.handler:access(CONF)
    lu.assertEquals(self.exit.status, 502)
  end
  lu.assertFalse(self.session_saved)
end

function TestUserinfoSession:test_non_json_response_is_502()
  self.authorization = "Bearer t"
  self.decoded.BODY = nil   -- cjson.decode 가 nil 을 돌려준다
  self.handler:access(CONF)
  lu.assertEquals(self.exit.status, 502)
  lu.assertFalse(self.session_saved)
end

-- ---------------------------------------------------------------- 세션

function TestUserinfoSession:test_existing_session_skips_idp()
  self.session_exists = true
  self.session_identity = { sub = "bob", email = "b@x.io" }
  self.handler:access(CONF)
  lu.assertNil(self.exit)
  lu.assertEquals(#self.http_calls, 0)
  lu.assertFalse(self.session_saved)
  lu.assertEquals(self.req_headers["X-User-Sub"], "bob")
  lu.assertEquals(self.req_headers["X-User-Email"], "b@x.io")
end

function TestUserinfoSession:test_session_without_identity_falls_back_to_token()
  self.session_exists = true
  self.session_identity = nil
  self.handler:access(CONF)
  lu.assertEquals(self.exit.status, 401)
  lu.assertEquals(#self.http_calls, 0)
end

function TestUserinfoSession:test_identity_headers_from_client_are_cleared()
  self.session_exists = true
  self.session_identity = { sub = "bob" }  -- email 없음
  self.handler:access(CONF)
  local cleared = {}
  for _, k in ipairs(self.cleared) do cleared[k] = true end
  lu.assertTrue(cleared["X-User-Sub"])
  lu.assertTrue(cleared["X-User-Email"])
  lu.assertNil(self.req_headers["X-User-Email"])
end

function TestUserinfoSession:test_session_save_failure_is_500()
  self.authorization = "Bearer t"
  self.save_ok = false
  self.handler:access(CONF)
  lu.assertEquals(self.exit.status, 500)
end

function TestUserinfoSession:test_priority_and_version()
  lu.assertEquals(self.handler.PRIORITY, 1000)
  lu.assertEquals(self.handler.VERSION, "0.1.0")
end

-- ---------------------------------------------------------------- schema

-- schema.lua 는 kong.db.schema.typedefs 를 require 하므로 stub 으로 대체해 읽는다.
-- typedefs.url 은 Kong 에서 호출해서 옵션을 덧붙이는 형태({ required = true })로 쓰므로 callable 로 만든다.
local function config_fields()
  local url = setmetatable({ type = "string" }, {
    __call = function(_, opts) local o = { type = "string" } for k, v in pairs(opts) do o[k] = v end return o end,
  })
  local saved = package.loaded["kong.db.schema.typedefs"]
  package.loaded["kong.db.schema.typedefs"] = { no_consumer = {}, protocols_http = {}, url = url }
  package.loaded["kong.plugins.userinfo-session.schema"] = nil
  local schema = require("kong.plugins.userinfo-session.schema")
  package.loaded["kong.db.schema.typedefs"] = saved
  package.loaded["kong.plugins.userinfo-session.schema"] = nil
  for _, field in ipairs(schema.fields) do
    if field.config then
      local by_name = {}
      for _, f in ipairs(field.config.fields) do
        for name, def in pairs(f) do by_name[name] = def end
      end
      return by_name
    end
  end
end

function TestUserinfoSession:test_schema_defaults_and_required()
  local f = config_fields()
  lu.assertTrue(f.userinfo_url.required)
  lu.assertTrue(f.session_secret.required)
  lu.assertEquals(f.cookie_name.default, "userinfo_session")
  lu.assertEquals(f.session_ttl.default, 300)
  lu.assertEquals(f.http_timeout.default, 3000)
  lu.assertEquals(f.ssl_verify.default, true)
end

os.exit(lu.LuaUnit.run())
