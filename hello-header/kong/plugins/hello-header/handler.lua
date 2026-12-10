local HelloHeaderHandler = {
  PRIORITY = 1000,
  VERSION = "0.1.0",
}

-- 요청 단계: backend로 가는 요청에 X-Hello 헤더를 추가한다.
function HelloHeaderHandler:access(conf)
  kong.service.request.set_header("X-Hello", conf.message)
end

-- 응답 단계: 클라이언트로 가는 응답에 X-Hello-Resp 헤더를 추가한다.
function HelloHeaderHandler:header_filter(conf)
  kong.response.set_header("X-Hello-Resp", conf.message)
end

return HelloHeaderHandler
