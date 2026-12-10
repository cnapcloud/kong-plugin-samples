-- 단위테스트: Kong 없이 luaunit + 최소 mock 으로 handler 를 검증한다.
package.path = "./?.lua;" .. package.path

local lu = require("luaunit")

TestHelloHeader = {}

function TestHelloHeader:setUp()
  -- 호출된 set_header 인자를 기록하는 kong PDK mock
  self.saved_kong = _G.kong
  self.request_headers = {}
  self.response_headers = {}
  local request_headers, response_headers = self.request_headers, self.response_headers
  _G.kong = {
    service = { request = { set_header = function(k, v) request_headers[k] = v end } },
    response = { set_header = function(k, v) response_headers[k] = v end },
  }
  package.loaded["kong.plugins.hello-header.handler"] = nil
  self.handler = require("kong.plugins.hello-header.handler")
end

function TestHelloHeader:tearDown()
  _G.kong = self.saved_kong
  package.loaded["kong.plugins.hello-header.handler"] = nil
end

function TestHelloHeader:test_access_sets_request_header()
  self.handler:access({ message = "from-test" })
  lu.assertEquals(self.request_headers["X-Hello"], "from-test")
  lu.assertNil(self.response_headers["X-Hello-Resp"])
end

function TestHelloHeader:test_access_uses_default_message_from_schema()
  -- schema 에 선언된 기본값이 "hello" 인지 확인하고, 그 값이 그대로 헤더가 된다.
  local default
  for _, f in ipairs(self:schema_message_fields()) do default = f.message.default end
  lu.assertEquals(default, "hello")
  self.handler:access({ message = default })
  lu.assertEquals(self.request_headers["X-Hello"], "hello")
end

function TestHelloHeader:test_header_filter_sets_response_header()
  self.handler:header_filter({ message = "from-test" })
  lu.assertEquals(self.response_headers["X-Hello-Resp"], "from-test")
  lu.assertNil(self.request_headers["X-Hello"])
end

function TestHelloHeader:test_priority_and_version()
  lu.assertEquals(self.handler.PRIORITY, 1000)
  lu.assertEquals(self.handler.VERSION, "0.1.0")
end

-- schema.lua 는 kong.db.schema.typedefs 를 require 하므로 단위테스트에서는 stub 으로 대체해 읽는다.
function TestHelloHeader:schema_message_fields()
  local saved = package.loaded["kong.db.schema.typedefs"]
  package.loaded["kong.db.schema.typedefs"] = { no_consumer = {}, protocols_http = {} }
  package.loaded["kong.plugins.hello-header.schema"] = nil
  local schema = require("kong.plugins.hello-header.schema")
  package.loaded["kong.db.schema.typedefs"] = saved
  package.loaded["kong.plugins.hello-header.schema"] = nil
  for _, field in ipairs(schema.fields) do
    if field.config then return field.config.fields end
  end
end

os.exit(lu.LuaUnit.run())
