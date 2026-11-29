-- UniFi WiFi Presence - SmartThings Edge Driver
-- UniFi 컨트롤러에 접속된 클라이언트(MAC) 목록을 주기적으로 조회해
-- 등록된 단말이 접속되어 있으면 "재실", 일정 시간 끊겨 있으면 "외출"로 표시합니다.
--
-- 재실 단말 등록: 컨트롤러 화면의 '단말 목록'에서 토글을 켜면 등록, 끄면 해제
--   (예전 버전의 설정 'MAC 입력 칸' 값은 처음 실행 때 등록 목록으로 옮겨짐)
--
-- 화면: 편집 버튼이 생기는 textField 는 쓰지 않음. 짧은 상태 칸 + 토글 행 + 버튼

local Driver       = require "st.driver"
local capabilities = require "st.capabilities"
local log          = require "log"
local json         = require "st.json"
local cosock       = require "cosock"
local ltn12        = require "ltn12"
-- 주의: 파일 이름을 version.lua 로 하면 SmartThings 내장 모듈과 충돌함
local VERSION      = require "unifi_presence_version"

local https = cosock.asyncify "ssl.https"
local http  = cosock.asyncify "socket.http"
pcall(function() http.TIMEOUT = 15; https.TIMEOUT = 15 end)

local MAC_SLOTS     = { "mac1", "mac2", "mac3", "mac4", "mac5", "mac6" }   -- 예전 설정 칸 (옮기기용)
local ANYONE_KEY    = "anyone"
local REG_PREFIX    = "dev:"   -- 목록에서 등록한 단말의 자식 장치 키 접두어
local PROFILE_CTRL  = "unifi-controller"
local PROFILE_CHILD = "unifi-presence"
local HISTORY_MAX   = 50     -- 컨트롤러에 보관할 이력 개수
local STALE_SECONDS = 300    -- 클래식 API: 마지막 통신이 이보다 오래된 단말은 미접속으로 간주
local ROWS          = { "A", "B", "C", "D", "E", "F", "G", "H" }   -- (예전 단말 목록 행, 명령 호환용)

local LABEL = { [true] = "재실 감지됨", [false] = "외출 감지됨" }
local SHORT = { [true] = "재실", [false] = "외출" }

-- 장치별 런타임 상태 (메모리)
local timers     = {}  -- [parent.id] = timer
local sessions   = {}  -- [parent.id] = { cookie=, csrf= }
local siteIds    = {}  -- [parent.id] = integration API site id
local useClassicWithKey = {} -- [parent.id] = true (integration API 미지원 시)
local polling    = {}  -- [parent.id] = 조회 시작 시각 (중복 조회 방지)
local fail_count = {}  -- [parent.id] = 연속 실패 횟수
local first_fail = {}  -- [parent.id] = 연속 실패가 시작된 시각
local last_found = {}  -- [parent.id] = 마지막 조회 결과 { [mac] = info }
local cur_interval = {} -- [parent.id] = 현재 조회 주기(초)
local FAST_INTERVAL = 5 -- 외출자가 있을 때 조회 주기 (귀가를 빨리 감지)

---------------------------------------------------------------------------
-- 유틸
---------------------------------------------------------------------------
local function normalize_mac(s)
  if type(s) ~= "string" then return nil end
  local hex = s:lower():gsub("[^0-9a-f]", "")
  if #hex ~= 12 then return nil end
  return (hex:gsub("(%x%x)", "%1:"):sub(1, 17))
end

local function parse_macs(s)
  local list = {}
  if type(s) ~= "string" then return list end
  for token in s:gmatch("[^,;/%s]+") do
    local m = normalize_mac(token)
    if m then table.insert(list, m) end
  end
  return list
end

local function is_child(device)
  return device.parent_assigned_child_key ~= nil
end

local function pref(device, name, default)
  local v = device.preferences and device.preferences[name]
  if v == nil then return default end
  return v
end

local function base_url(device)
  return string.format("https://%s:%d", pref(device, "ctrlIp", "192.168.1.1"), pref(device, "ctrlPort", 443))
end

local function find_child(driver, parent, key)
  for _, d in ipairs(driver:get_devices()) do
    if d.parent_device_id == parent.id and d.parent_assigned_child_key == key then
      return d
    end
  end
  return nil
end

local function children_of(driver, parent)
  local list = {}
  for _, d in ipairs(driver:get_devices()) do
    if d.parent_device_id == parent.id then table.insert(list, d) end
  end
  return list
end

local function find_controller(driver)
  for _, d in ipairs(driver:get_devices()) do
    if not is_child(d) then return d end
  end
  return nil
end

-- UTF-8 문자 단위로 자르기
local function utf8_cut(s, n)
  local ok, pos = pcall(utf8.offset, s, n + 1)
  if ok and pos then return s:sub(1, pos - 1) end
  return s
end

local tz_offset_hours = 9   -- 컨트롤러 설정 '시간대'로 갱신됨

local function now_text(fmt)
  return os.date("!" .. (fmt or "%Y-%m-%d %H:%M:%S"), os.time() + tz_offset_hours * 3600)
end

local function mac_text(m) return tostring(m):upper() end   -- 전체 MAC "78:3F:4D:87:AD:4C"

-- 장치 이름에서 '재실 - ' 접두어를 빼서 짧게
local function short_name(label)
  return (tostring(label or ""):gsub("^재실 %- ", ""))
end

local function get_json_field(device, key)
  local s = device:get_field(key)
  if type(s) ~= "string" then return {} end
  local ok, v = pcall(json.decode, s)
  if ok and type(v) == "table" then return v end
  return {}
end

local function set_json_field(device, key, value)
  device:set_field(key, json.encode(value), { persist = true })
end


---------------------------------------------------------------------------
-- 커스텀 capability (배포 워크플로가 custom_ids.lua 생성)
--   presence : 재실 장치   (presence, statusText, lastChanged)
--   status   : 컨트롤러 현황 (summary, connection, lastEvent)
--   list     : 단말 목록 (info, target, view, textA~H / toggleA~H, nextPage, prevPage, nextTarget, toggleView, refreshList)
---------------------------------------------------------------------------
local CUSTOM_IDS = {}
do
  local ok, ids = pcall(require, "custom_ids")
  if ok and type(ids) == "table" then CUSTOM_IDS = ids end
end
local CAP = {}   -- 실행 중 불러온 capability 객체

-- 커스텀 capability 는 드라이버 실행 중(코루틴 안)에 불러와야 정의를 제대로 받는다.
-- 정의를 못 받으면 라이브러리가 빈 껍데기(placeholder)를 돌려주므로, 속성이 실제로 있는지 확인한다.
local PROBE = { presence = "statusText", status = "summary", list = "info" }
local function ensure_caps()
  for key, probe in pairs(PROBE) do
    local id = CUSTOM_IDS[key]
    if id and not CAP[key] then
      local ok, cap = pcall(function() return capabilities[id] end)
      local ok2, attr = false, nil
      if ok and cap then ok2, attr = pcall(function() return cap[probe] end) end
      if ok2 and type(attr) == "table" then
        CAP[key] = cap
      else
        log.error(string.format("[UniFi] 커스텀 capability 로드 실패: %s (%s)", id, tostring(attr or cap)))
      end
    end
  end
end

-- 커스텀 속성 emit (실패해도 드라이버는 계속 동작)
local function emit_attr(device, cap, attr, value, force, hidden)
  if not cap then return end
  if type(value) == "string" then value = utf8_cut(value, 100) end
  local ok, err = pcall(function()
    local opts = {}
    if force then opts.state_change = true end
    if hidden then opts.visibility = { displayed = false } end   -- 기록(History) 탭에 안 남김
    device:emit_event(cap[attr](value, opts))
  end)
  if not ok then log.warn(string.format("[UniFi] %s.%s 표시 실패: %s", device.label, attr, tostring(err))) end
end

-- 같은 값이면 다시 보내지 않음 (기록 탭이 지저분해지지 않도록)
local function set_once(device, capkey, attr, value)
  local cap = CAP[capkey]
  if not cap then return end
  value = utf8_cut(tostring(value), 100)
  local field = "shown_" .. capkey .. "_" .. attr
  if device:get_field(field) == value then return end
  device:set_field(field, value)
  emit_attr(device, cap, attr, value, false, true)
end

-- 화면 캐시를 비워 다음 갱신 때 모든 값을 다시 보내게 함
local function clear_shown(device)
  local attrs = { "statusText", "lastChanged", "summary", "connection", "lastEvent", "info", "target", "view" }
  for _, r in ipairs(ROWS) do table.insert(attrs, "text" .. r) end
  for _, capkey in ipairs({ "presence", "status", "list" }) do
    for _, attr in ipairs(attrs) do device:set_field("shown_" .. capkey .. "_" .. attr, nil) end
  end
end

local function current_presence(device)
  return device:get_latest_state("main", capabilities.presenceSensor.ID,
    capabilities.presenceSensor.presence.NAME)
end

local function current_status(device)
  if not CAP.presence then return nil end
  return device:get_latest_state("main", CAP.presence.ID, "presence")
end

---------------------------------------------------------------------------
-- 재실 장치 표시 (짧은 상태 칸 2개: "재실 감지됨" / "11-29 09:46")
---------------------------------------------------------------------------
local function migrate_change_text(device)
  local t = device:get_field("last_change_text")
  if type(t) ~= "string" then return end
  -- v1.4: "🏠 재실 감지됨 · 2026-11-29 00:43:06" / v1.5: "11-29 00:43:06 재실 감지됨"
  local md, hm = t:match("%d%d%d%d%-(%d%d%-%d%d) (%d%d:%d%d)")
  if not md then md, hm = t:match("^(%d%d%-%d%d) (%d%d:%d%d)") end
  if md and t ~= md .. " " .. hm then
    device:set_field("last_change_text", md .. " " .. hm, { persist = true })
  end
end

local function render_child(device)
  migrate_change_text(device)
  local present = current_presence(device) == "present"
  set_once(device, "presence", "statusText", LABEL[present])
  local err = device:get_field("shown_error")
  set_once(device, "presence", "lastChanged", err and ("조회 실패") or (device:get_field("last_change_text") or "-"))
end

-- 재실/외출 반영. 실제로 상태가 바뀌었으면 true 반환
-- 표준 presenceSensor 와 앱 표시용 커스텀 값을 각각 확인해, 둘 중 하나라도 다르면 다시 보낸다
local function set_presence(device, present, reason)
  local std        = present and "present" or "not present"
  local want       = present and "present" or "away"
  local std_ok     = current_presence(device) == std
  local display_ok = (CAP.presence == nil) or (current_status(device) == want)
  if std_ok and display_ok then return false end

  if std_ok then
    log.info(string.format("[UniFi] %s 화면 표시 보정 → %s", device.label, LABEL[present]))
  else
    log.info(string.format("[재실 기록] %s : %s (%s)%s", device.label, LABEL[present], now_text(),
      reason and (" - " .. reason) or ""))
    device:set_field("last_change_text", now_text("%m-%d %H:%M"), { persist = true })
  end

  device:emit_event(present and capabilities.presenceSensor.presence.present()
                             or capabilities.presenceSensor.presence.not_present())
  device:set_field("shown_error", nil)
  emit_attr(device, CAP.presence, "presence", want, false, true)
  render_child(device)
  return not std_ok
end

local function show_error(device, msg)
  if device:get_field("shown_error") == msg then return end
  device:set_field("shown_error", msg)
  render_child(device)
end

local function clear_error(device)
  if not device:get_field("shown_error") then return end
  device:set_field("shown_error", nil)
  render_child(device)
end

---------------------------------------------------------------------------
-- 컨트롤러 현황 / 기록
---------------------------------------------------------------------------
local function set_connection(parent, text) set_once(parent, "status", "connection", text) end

-- 기록은 컨트롤러 '기록(History)' 탭에 쌓임 (lastEvent 를 state_change 로 매번 보냄)
local function add_history(parent, line)
  local hist = get_json_field(parent, "history_json")
  table.insert(hist, 1, now_text("%m-%d %H:%M:%S") .. " " .. line)
  while #hist > HISTORY_MAX do table.remove(hist) end
  set_json_field(parent, "history_json", hist)
  log.info("[이력] " .. line)
  parent:set_field("shown_status_lastEvent", line)
  emit_attr(parent, CAP.status, "lastEvent", now_text("%H:%M") .. " " .. line, true)
end

---------------------------------------------------------------------------
-- 등록 목록 (컨트롤러에 JSON 으로 저장)
--   { key = "dev:aa:bb:..." 또는 예전 "mac1", macs = { ... }, name = "무석 아이폰" }
---------------------------------------------------------------------------
local function get_registry(parent)
  local reg = get_json_field(parent, "registry_json")
  -- v1.4/1.5 형식 { mac, name } → 새 형식
  for _, e in ipairs(reg) do
    if e.mac and not e.macs then e.macs = { e.mac }; e.key = REG_PREFIX .. e.mac; e.mac = nil end
  end
  return reg
end

local function save_registry(parent, reg) set_json_field(parent, "registry_json", reg) end

-- 예전 설정 'MAC 입력 칸' 값을 등록 목록으로 한 번 옮김 (기존 재실 장치는 그대로 유지)
local function migrate_slots(driver, parent)
  if parent:get_field("slots_migrated") then return end
  local reg = get_registry(parent)
  local have = {}
  for _, e in ipairs(reg) do have[e.key] = true end
  local moved = {}
  for i, key in ipairs(MAC_SLOTS) do
    local macs = parse_macs(pref(parent, key, ""))
    if #macs > 0 and not have[key] then
      local child = find_child(driver, parent, key)
      local name = child and short_name(child.label) or ("사람 " .. i)
      table.insert(moved, { key = key, macs = macs, name = name })
      log.info(string.format("[UniFi] 설정 칸 %s → 등록 목록으로 이동: %s (%s)", key, name, table.concat(macs, ", ")))
    end
  end
  for _, e in ipairs(reg) do table.insert(moved, e) end   -- 설정 칸 단말을 앞쪽에
  reg = moved
  save_registry(parent, reg)
  parent:set_field("slots_migrated", true, { persist = true })
  log.info(string.format("[UniFi] 설정 칸 옮기기 완료: 등록 %d개", #reg))
end

local function registry_find_mac(parent, mac)
  for i, e in ipairs(get_registry(parent)) do
    for _, m in ipairs(e.macs or {}) do
      if m == mac then return e, i end
    end
  end
  return nil
end

local function registry_remove_key(parent, key)
  local reg, out = get_registry(parent), {}
  for _, e in ipairs(reg) do
    if e.key ~= key then table.insert(out, e) end
  end
  save_registry(parent, out)
end

-- 재실 판정 대상 목록
local function members(parent)
  local list = {}
  for _, e in ipairs(get_registry(parent)) do
    table.insert(list, { key = e.key, macs = e.macs or {}, label = "재실 - " .. (e.name or "단말") })
  end
  return list
end

---------------------------------------------------------------------------
-- HTTP
---------------------------------------------------------------------------
local function request(method, url, headers, body)
  local chunks = {}
  headers = headers or {}
  headers["Accept"] = headers["Accept"] or "application/json"
  if body then
    headers["Content-Type"] = "application/json"
    headers["Content-Length"] = tostring(#body)
  end
  local client = url:match("^https") and https or http
  local started = os.time()
  local ok, r1, code, resp_headers = pcall(client.request, {
    url     = url,
    method  = method,
    headers = headers,
    source  = body and ltn12.source.string(body) or nil,
    sink    = ltn12.sink.table(chunks),
    protocol = "any",
    verify  = "none",               -- UniFi 자체서명 인증서 허용
    options = { "all" },
  })
  local path = url:gsub("^https?://[^/]+", "")
  if not ok then
    log.warn(string.format("[UniFi] %s %s → 오류: %s", method, path, tostring(r1)))
    return nil, "request error: " .. tostring(r1)
  end
  if r1 == nil then
    log.warn(string.format("[UniFi] %s %s → 연결 실패: %s (%ds)", method, path, tostring(code), os.time() - started))
    return nil, "connection failed: " .. tostring(code)
  end
  local resp = table.concat(chunks)
  log.debug(string.format("[UniFi] %s %s → HTTP %s, %d bytes", method, path, tostring(code), #resp))
  if tonumber(code) ~= 200 then
    log.warn(string.format("[UniFi] %s %s → HTTP %s: %s", method, path, tostring(code), resp:sub(1, 200)))
  end
  return tonumber(code), resp, resp_headers or {}
end

local function decode(body)
  local ok, obj = pcall(json.decode, body or "")
  if ok and type(obj) == "table" then return obj end
  return nil
end

---------------------------------------------------------------------------
-- UniFi API
---------------------------------------------------------------------------
-- 로그인 (아이디/비밀번호 방식)
local function login(device)
  local is_os = pref(device, "ctrlType", "unifios") == "unifios"
  local url = base_url(device) .. (is_os and "/api/auth/login" or "/api/login")
  local body = json.encode({
    username = pref(device, "username", ""),
    password = pref(device, "password", ""),
    remember = true,
  })
  local code, resp, hdr = request("POST", url, {}, body)
  if code == nil then return false, resp end   -- 연결 자체 실패 (describe 에서 설명)
  if code ~= 200 then
    return false, "로그인 실패(HTTP " .. tostring(code) .. ") - 아이디/비밀번호/컨트롤러 종류 확인"
  end
  local sc = hdr["set-cookie"] or ""
  local parts = {}
  for _, name in ipairs({ "TOKEN", "unifises", "csrf_token" }) do
    local v = sc:match(name .. "=([^;,%s]+)")
    if v then table.insert(parts, name .. "=" .. v) end
  end
  if #parts == 0 then return false, "login ok but no session cookie" end
  sessions[device.id] = {
    cookie = table.concat(parts, "; "),
    csrf   = hdr["x-csrf-token"] or hdr["x-updated-csrf-token"] or sc:match("csrf_token=([^;,%s]+)"),
  }
  log.info("[UniFi] 로그인 성공")
  return true
end

local function client_name(c)
  local n = c.name or c.hostname or c.display_name
  if type(n) ~= "string" or n == "" then return nil end
  return n
end

-- 클래식 API: stat/sta  → { [mac] = {name, ip, wireless} }, nil, 설명
local function fetch_classic(device, headers)
  local site = pref(device, "site", "default")
  local path = (pref(device, "ctrlType", "unifios") == "unifios")
    and ("/proxy/network/api/s/" .. site .. "/stat/sta")
    or  ("/api/s/" .. site .. "/stat/sta")
  local code, body = request("GET", base_url(device) .. path, headers)
  if code ~= 200 then return nil, code or body end
  local obj = decode(body)
  if not obj or type(obj.data) ~= "table" then return nil, "bad json" end

  -- 마지막 통신 시각 기준(컨트롤러 시계 기준으로 상대 비교)으로 끊긴 단말 제외
  local newest = 0
  for _, c in ipairs(obj.data) do
    local ls = tonumber(c.last_seen)
    if ls and ls > newest then newest = ls end
  end
  local found, count, stale = {}, 0, 0
  for _, c in ipairs(obj.data) do
    local m = normalize_mac(c.mac)
    local ls = tonumber(c.last_seen)
    if m then
      if ls and newest > 0 and (newest - ls) > STALE_SECONDS then
        stale = stale + 1
      else
        found[m] = { name = client_name(c), ip = c.ip, wireless = not c.is_wired }
        count = count + 1
      end
    end
  end
  return found, nil, string.format("classic API, 접속 %d대%s", count,
    stale > 0 and string.format(" (끊긴 단말 %d대 제외)", stale) or "")
end

-- Integration API(v1, API 키) → { [mac] = {name, ip, wireless} }
local function fetch_integration(device)
  local key = pref(device, "apiKey", "")
  local hdr = { ["X-API-KEY"] = key }
  local base = base_url(device) .. "/proxy/network/integration/v1"

  if not siteIds[device.id] then
    local code, body = request("GET", base .. "/sites?limit=200", hdr)
    if code ~= 200 then return nil, code or body end
    local obj = decode(body)
    if not obj or type(obj.data) ~= "table" or #obj.data == 0 then return nil, "no site" end
    local want = pref(device, "site", "default")
    local sel = obj.data[1].id
    for _, s in ipairs(obj.data) do
      if s.internalReference == want or s.name == want or s.id == want then sel = s.id break end
    end
    siteIds[device.id] = sel
    log.info(string.format("[UniFi] 사이트 선택: %s (요청: %s)", tostring(sel), want))
  end

  local found, count, offset, limit = {}, 0, 0, 200
  for _ = 1, 20 do
    local url = string.format("%s/sites/%s/clients?offset=%d&limit=%d", base, siteIds[device.id], offset, limit)
    local code, body = request("GET", url, hdr)
    if code ~= 200 then
      if code == 404 or code == 400 then siteIds[device.id] = nil end
      return nil, code or body
    end
    local obj = decode(body)
    if not obj or type(obj.data) ~= "table" then return nil, "bad json" end
    for _, c in ipairs(obj.data) do
      local m = normalize_mac(c.macAddress or c.mac)
      if m then
        found[m] = { name = client_name(c), ip = c.ipAddress or c.ip,
                     wireless = (c.type == nil) or (tostring(c.type):upper() == "WIRELESS") }
        count = count + 1
      end
    end
    local total = tonumber(obj.totalCount) or 0
    offset = offset + #obj.data
    if #obj.data == 0 or offset >= total then break end
  end
  return found, nil, string.format("integration API, 접속 %d대", count)
end

-- 오류 코드를 사람이 읽을 수 있는 설명으로
local function describe(err)
  if type(err) == "number" then
    if err == 401 or err == 403 then return "인증 실패(HTTP " .. err .. ") - API 키/계정 확인" end
    if err == 404 then return "주소 없음(HTTP 404) - 컨트롤러 종류/포트/사이트 확인" end
    return "HTTP " .. err
  end
  local s = tostring(err)
  if s:find("timeout") then return "응답 없음(timeout) - IP/포트 확인" end
  if s:find("refused") then return "연결 거부 - 포트 확인 (UniFi OS=443, 구형=8443)" end
  if s:find("unreachable") or s:find("no route") then return "네트워크 도달 불가 - IP 확인" end
  return s
end

-- 접속 중인 MAC 목록 가져오기 → found, err, info
local function fetch_clients(device)
  local auth = pref(device, "authType", "apikey")

  if auth == "apikey" then
    if pref(device, "apiKey", "") == "" then return nil, "API 키가 비어 있습니다 (컨트롤러 설정)" end
    local ierr
    if not useClassicWithKey[device.id] then
      local found, err, info = fetch_integration(device)
      if found then return found, nil, info end
      ierr = err
      if err == 401 or err == 403 then return nil, "API 키 " .. describe(err) end
      log.warn("[UniFi] integration API 실패(" .. tostring(err) .. "), 클래식 API로 재시도")
    end
    local found, err, info = fetch_classic(device, { ["X-API-KEY"] = pref(device, "apiKey", "") })
    if found then useClassicWithKey[device.id] = true; return found, nil, info end
    if ierr ~= nil and describe(ierr) ~= describe(err) then
      return nil, string.format("integration: %s / classic: %s", describe(ierr), describe(err))
    end
    return nil, describe(err)
  end

  -- 아이디/비밀번호 방식
  if pref(device, "username", "") == "" then return nil, "아이디가 비어 있습니다 (컨트롤러 설정)" end
  for attempt = 1, 2 do
    if not sessions[device.id] then
      local ok, err = login(device)
      if not ok then return nil, describe(err) end
    end
    local s = sessions[device.id]
    local hdr = { ["Cookie"] = s.cookie }
    if s.csrf then hdr["X-CSRF-Token"] = s.csrf end
    local found, err, info = fetch_classic(device, hdr)
    if found then return found, nil, info end
    if (err == 401 or err == 403) and attempt == 1 then
      sessions[device.id] = nil   -- 세션 만료 → 재로그인
    else
      return nil, describe(err)
    end
  end
  return nil, "unknown"
end

---------------------------------------------------------------------------
-- 자식 장치 관리
---------------------------------------------------------------------------
local function create_child(driver, parent, key, label)
  if find_child(driver, parent, key) then return end
  log.info("[UniFi] 재실 장치 생성: " .. label .. " (" .. key .. ")")
  driver:try_create_device({
    type = "EDGE_CHILD",
    label = label,
    profile = PROFILE_CHILD,
    parent_device_id = parent.id,
    parent_assigned_child_key = key,
    manufacturer = "Ubiquiti",
    model = "UniFi WiFi Presence",
    vendor_provided_label = label,
  })
end

local function sync_children(driver, parent)
  for _, m in ipairs(members(parent)) do
    create_child(driver, parent, m.key, m.label)
  end
  if pref(parent, "anyone", true) then
    create_child(driver, parent, ANYONE_KEY, "재실 - 누군가 재실")
  end
end

-- 부모 + 모든 자식 장치 온라인 처리 (매 조회마다 → 앱의 '오프라인' 표시 방지)
local function ensure_online(driver, parent)
  parent:online()
  for _, d in ipairs(children_of(driver, parent)) do d:online() end
end

---------------------------------------------------------------------------
-- 재실 단말 등록/해제 (관리 웹페이지에서 호출)
---------------------------------------------------------------------------
local MOBILE_WORDS = { "iphone", "ipad", "watch", "galaxy", "android", "pixel", "phone", "sm%-", "redmi",
                       "oneplus", "xperia", "tablet" }
local IOT_WORDS = { "lge", "webos", "lumi", "esp", "tuya", "shelly", "tasmota", "roborock", "xiaomi", "yeelight",
                    "tv", "printer", "epson", "canon", "brother", "cam", "nest", "echo", "alexa", "chromecast",
                    "sonos", "hue", "smartthings", "aqara", "broadlink", "dyson", "gateway", "hub", "plug",
                    "bulb", "light", "air", "_open", "^mac$", "^mac%s", "macbook", "imac", "desktop", "pc", "nas",
                    "synology", "switch", "speaker", "homepod", "appletv", "boiler", "washer", "dryer" }

-- 휴대폰·워치·태블릿으로 보이는 단말인지 (이름 키워드 → 무작위 MAC 여부)
local function is_mobile(mac, name)
  local n = tostring(name or ""):lower()
  for _, w in ipairs(MOBILE_WORDS) do if n:find(w) then return true end end
  for _, w in ipairs(IOT_WORDS) do if n:find(w) then return false end end
  local b = tonumber(tostring(mac):sub(1, 2), 16) or 0
  return (b & 2) == 2   -- 무작위(개인정보 보호) MAC 은 대부분 휴대폰·워치
end

-- 등록 이름 (앱에서 장치 이름을 바꾸면 sync_child_name, 웹페이지에서 바꾸면 rename_entry 가 갱신)
local function display_name(driver, parent, e)
  if e.name and e.name ~= "" then return e.name end
  local child = e.key and find_child(driver, parent, e.key)
  if child then return short_name(child.label) end
  return "이름 없음"
end

local function client_label(parent, mac)
  local info = (last_found[parent.id] or {})[mac] or {}
  if info.name and info.name ~= "" then return info.name end
  return "단말 " .. mac_text(mac):sub(-8)
end

-- 단말 등록: target_key 가 있으면 그 사람에 추가, 없으면 새 재실 장치
local function register_mac(driver, parent, mac, target_key)
  if registry_find_mac(parent, mac) then return false, "이미 등록된 단말" end
  local uname = client_label(parent, mac)
  local reg = get_registry(parent)
  if target_key and target_key ~= "" and target_key ~= "new" then
    for _, x in ipairs(reg) do
      if x.key == target_key then
        table.insert(x.macs, mac)
        x.names = x.names or {}
        x.names[mac] = uname
        save_registry(parent, reg)
        local owner = display_name(driver, parent, x)
        log.info(string.format("[UniFi] %s 에 단말 추가: %s (%s)", owner, uname, mac))
        add_history(parent, owner .. " 에 " .. uname .. " 추가")
        return true
      end
    end
    return false, "대상을 찾을 수 없음"
  end
  local key, n, used = REG_PREFIX .. mac, 1, {}
  for _, x in ipairs(reg) do used[x.key] = true end
  while used[key] do n = n + 1; key = REG_PREFIX .. mac .. "#" .. n end
  table.insert(reg, { key = key, macs = { mac }, name = uname, names = { [mac] = uname } })
  save_registry(parent, reg)
  log.info(string.format("[UniFi] 재실 단말 등록: %s (%s)", uname, mac))
  add_history(parent, uname .. " 등록")
  create_child(driver, parent, key, "재실 - " .. uname)
  return true
end

-- 단말 해제: 그 사람의 마지막 단말이면 재실 장치도 삭제
local function unregister_mac(driver, parent, mac)
  local reg = get_registry(parent)
  for i, x in ipairs(reg) do
    for _, m in ipairs(x.macs or {}) do
      if m == mac then
        local owner = display_name(driver, parent, x)
        local rest = {}
        for _, mm in ipairs(x.macs) do if mm ~= mac then table.insert(rest, mm) end end
        if #rest == 0 then
          table.remove(reg, i)
          save_registry(parent, reg)
          log.info(string.format("[UniFi] 재실 단말 해제: %s (%s)", owner, mac))
          add_history(parent, owner .. " 등록 해제")
          local child = find_child(driver, parent, x.key)
          if child then driver:try_delete_device(child.id) end
        else
          x.macs = rest
          if x.names then x.names[mac] = nil end
          save_registry(parent, reg)
          log.info(string.format("[UniFi] %s 에서 단말 제거: %s", owner, mac))
          add_history(parent, owner .. " 단말 제거 " .. mac_text(mac):sub(-5))
        end
        return true
      end
    end
  end
  return false, "등록되지 않은 단말"
end

local function rename_entry(driver, parent, key, name)
  name = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if name == "" then return false, "이름이 비어 있음" end
  name = utf8_cut(name, 30)
  local reg = get_registry(parent)
  for _, x in ipairs(reg) do
    if x.key == key then
      local old = display_name(driver, parent, x)
      x.name = name
      save_registry(parent, reg)
      add_history(parent, old .. " → " .. name .. " 이름 변경")
      return true
    end
  end
  return false, "대상을 찾을 수 없음"
end

-- 앱에서 재실 장치 이름을 바꾸면 등록 이름도 바꿈
local function sync_child_name(driver, device)
  local key = device.parent_assigned_child_key
  if not key or key == ANYONE_KEY then return end
  local parent = driver:get_device_info(device.parent_device_id)
  if not parent then return end
  local name = short_name(device.label)
  local reg, changed = get_registry(parent), false
  for _, e in ipairs(reg) do
    if e.key == key and e.name ~= name then
      log.info(string.format("[UniFi] 장치 이름 변경 반영: %s → %s", tostring(e.name), name))
      e.name = name; changed = true
    end
  end
  if changed then save_registry(parent, reg) end
end

---------------------------------------------------------------------------
-- 관리 웹페이지 주소 (앱 화면에 한 줄로 표시)
---------------------------------------------------------------------------
local WEB_PORT  = 8099
local web_ports = {}   -- [parent.id] = 실제 열린 포트

local function web_url(driver, parent)
  local port = web_ports[parent.id]
  if not port then return "관리 페이지 준비 중" end
  local ip = driver.environment_info and driver.environment_info.hub_ipv4 or "허브IP"
  return string.format("http://%s:%d", ip, port)
end

local function render_web_info(driver, parent)
  if not CAP.list then return end
  set_once(parent, "list", "info", web_url(driver, parent))
end

---------------------------------------------------------------------------
-- 조회(폴링)
---------------------------------------------------------------------------
local poll

local function set_timer(driver, parent, interval)
  if timers[parent.id] then parent.thread:cancel_timer(timers[parent.id]) end
  timers[parent.id] = parent.thread:call_on_schedule(interval, function() poll(driver, parent) end, "unifi-poll")
  cur_interval[parent.id] = interval
end

function poll(driver, parent)
  ensure_caps()
  if polling[parent.id] and (os.time() - polling[parent.id]) < 60 then
    log.debug("[UniFi] 이전 조회 진행 중 → 건너뜀")
    return
  elseif polling[parent.id] then
    log.warn("[UniFi] 이전 조회가 60초 넘게 끝나지 않음 → 새로 조회")
  end
  polling[parent.id] = os.time()
  tz_offset_hours = tonumber(pref(parent, "tzOffset", 9)) or 9

  local ok, found, err, info = pcall(fetch_clients, parent)
  polling[parent.id] = nil
  if not ok then found, err = nil, found end

  -- 장치는 항상 온라인으로 유지 (실패 원인은 화면 문구로 표시)
  ensure_online(driver, parent)

  local now = os.time()
  local away_delay = tonumber(pref(parent, "awayDelay", 180)) or 180
  local list = members(parent)
  local results = {}

  if not found then
    fail_count[parent.id] = (fail_count[parent.id] or 0) + 1
    first_fail[parent.id] = first_fail[parent.id] or now
    local msg = tostring(err)
    local failing_for = now - first_fail[parent.id]
    log.error(string.format("[UniFi] 조회 실패(%d회 연속, %d초째): %s", fail_count[parent.id], failing_for, msg))
    if fail_count[parent.id] < 2 then return end   -- 한 번의 일시적 오류는 무시

    set_connection(parent, "실패: " .. utf8_cut(msg, 20))
    for _, d in ipairs(children_of(driver, parent)) do show_error(d, msg) end

    -- 감지할 수 없는 상태가 '외출 판정 지연' 이상 이어지면 외출 처리
    if not (pref(parent, "failAway", true) and failing_for >= away_delay) then return end
    for _, m in ipairs(list) do
      local child = find_child(driver, parent, m.key)
      if child then
        if set_presence(child, false, "조회 실패 " .. failing_for .. "초") then
          add_history(parent, short_name(child.label) .. " 외출(조회 실패)")
        end
        table.insert(results, { present = false })
      end
    end
  else
    if (fail_count[parent.id] or 0) > 0 then log.info("[UniFi] 조회 복구") end
    fail_count[parent.id] = 0
    first_fail[parent.id] = nil
    last_found[parent.id] = found
    for _, d in ipairs(children_of(driver, parent)) do clear_error(d) end
    set_connection(parent, "정상 v" .. VERSION)
    log.info("[UniFi] 조회 성공: " .. tostring(info))

    for _, m in ipairs(list) do
      local child = find_child(driver, parent, m.key)
      if child then
        local marks, connected = {}, false
        for _, mac in ipairs(m.macs) do
          local on = found[mac] ~= nil
          connected = connected or on
          table.insert(marks, mac .. (on and " 접속" or " 미접속"))
        end

        local present, reason
        if connected then
          child:set_field("last_seen", now, { persist = true })
          present, reason = true, "단말 접속"
        else
          local last = child:get_field("last_seen") or 0
          local gone = now - last
          if current_presence(child) == "present" and gone < away_delay then
            present, reason = true, string.format("미접속 %d초, %d초 후 외출 처리", gone, away_delay - gone)
          else
            present, reason = false, "등록 단말 모두 미접속"
          end
        end

        log.info(string.format("[UniFi] %s(%s): %s → %s (%s)", child.label, m.key,
          table.concat(marks, ", "), LABEL[present], reason))

        if set_presence(child, present, reason) then
          add_history(parent, short_name(child.label) .. " " .. SHORT[present])
        end
        table.insert(results, { present = present })
      end
    end
  end

  -- '누군가 재실' : 사람 장치 판정 중 하나라도 재실이면 재실
  local present_count = 0
  for _, r in ipairs(results) do if r.present then present_count = present_count + 1 end end
  local any = find_child(driver, parent, ANYONE_KEY)
  if any and #results > 0 then
    local any_present = present_count > 0
    log.info(string.format("[UniFi] %s: 재실 %d / %d명 → %s", any.label, present_count, #results, LABEL[any_present]))
    if set_presence(any, any_present, string.format("재실 %d/%d명", present_count, #results)) then
      add_history(parent, short_name(any.label) .. " " .. SHORT[any_present])
    end
  end

  set_once(parent, "status", "summary", string.format("재실 %d / %d명", present_count, #results))
  render_web_info(driver, parent)

  -- 외출자가 있으면 짧은 주기로 조회해 귀가를 빨리 감지
  if found then
    local base = tonumber(pref(parent, "pollInterval", 15)) or 15
    local want = base
    if pref(parent, "fastPoll", true) and present_count < #results then want = math.min(base, FAST_INTERVAL) end
    if want ~= cur_interval[parent.id] then
      log.info(string.format("[UniFi] 조회 주기 %d초 (외출 %d명)", want, #results - present_count))
      set_timer(driver, parent, want)
    end
  end
end

local function schedule(driver, parent)
  if timers[parent.id] then
    parent.thread:cancel_timer(timers[parent.id])
    timers[parent.id] = nil
  end
  set_timer(driver, parent, tonumber(pref(parent, "pollInterval", 15)) or 15)
  parent.thread:call_with_delay(2, function()
    poll(driver, parent)
  end)
end

local function reset_runtime(parent)
  sessions[parent.id] = nil
  siteIds[parent.id] = nil
  useClassicWithKey[parent.id] = nil
  fail_count[parent.id] = nil
  first_fail[parent.id] = nil
  cur_interval[parent.id] = nil
end

---------------------------------------------------------------------------
-- 관리 웹페이지 (허브가 직접 제공, 집 Wi-Fi 안에서만 열림)
--   GET  /            화면
--   GET  /api/state   현재 상태(JSON)
--   POST /api/action  {action=register|unregister|rename|refresh, ...}
--     → Content-Type: application/json 필수 (다른 사이트에서 몰래 보내는 요청 차단)
---------------------------------------------------------------------------
local PAGE_HTML = [==[<!doctype html>
<html lang="ko"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-title" content="UniFi 재실">
<title>UniFi 재실</title>
<style>
:root{--bg:#f4f5f7;--card:#fff;--fg:#16181d;--sub:#6b7280;--line:#e5e7eb;--accent:#2f6bff;--home:#14935a;--away:#9aa0a8}
@media (prefers-color-scheme:dark){:root{--bg:#0e0f12;--card:#1a1c21;--fg:#eceef2;--sub:#9096a0;--line:#2a2d34;--accent:#5b8cff;--home:#38c07f;--away:#6b7079}}
*{box-sizing:border-box}
html,body{overflow-x:hidden}
body{margin:0;background:var(--bg);color:var(--fg);font:9pt/1.45 -apple-system,BlinkMacSystemFont,"Apple SD Gothic Neo","Malgun Gothic",sans-serif;padding:14px 12px calc(28px + env(safe-area-inset-bottom))}
main{max-width:560px;margin:0 auto;width:100%}
.hint{color:var(--sub);font-size:8pt;margin:-2px 0 6px}
header{display:flex;align-items:baseline;justify-content:space-between;margin:2px 2px 12px}
h1{font-size:11pt;margin:0;font-weight:650}
.meta{color:var(--sub)}
.card{background:var(--card);border-radius:12px;padding:4px 12px;margin-bottom:12px}
.card h2{font-size:9pt;font-weight:600;color:var(--sub);margin:10px 0 4px;display:flex;justify-content:space-between;align-items:center;gap:8px}
.row{display:flex;align-items:center;gap:10px;padding:8px 0;border-top:1px solid var(--line)}
.card h2+.row,.person .row:first-child{border-top:0}
.row label{display:flex;align-items:center;gap:10px;flex:1;min-width:0;cursor:pointer}
input[type=checkbox]{width:16px;height:16px;accent-color:var(--accent);flex:none;margin:0}
.txt{min-width:0;overflow:hidden}
.mac{font:9pt ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;letter-spacing:.2px}
.name{color:var(--sub);font-size:8pt;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.person{padding:6px 0 4px;border-top:1px solid var(--line)}
.card .hint+.person{border-top:0}
.phead{display:flex;align-items:center;justify-content:space-between;padding:4px 0 0}
.pname{font-weight:600;font-size:9pt;background:none;border:0;color:var(--fg);padding:0;font:inherit;font-weight:600;cursor:pointer;text-align:left}
.badge{font-size:8pt;padding:1px 8px;border-radius:999px;color:#fff;background:var(--away)}
.badge.home{background:var(--home)}
.off{color:var(--sub);font-size:8pt;flex:none}
.sum{display:flex;gap:16px;padding:10px 0}
.sum b{display:block;font-size:11pt}
.sum span{color:var(--sub)}
select,button.small{font:inherit;color:var(--fg);background:var(--bg);border:1px solid var(--line);border-radius:8px;padding:3px 8px}
.seg{display:inline-flex;border:1px solid var(--line);border-radius:8px;overflow:hidden}
.seg button{font:inherit;border:0;background:none;color:var(--sub);padding:3px 9px;cursor:pointer}
.seg button.on{background:var(--accent);color:#fff}
.tools{display:flex;gap:8px;align-items:center;flex-wrap:wrap;padding:2px 0 8px}
.hist{padding:5px 0;border-top:1px solid var(--line);color:var(--fg)}
.hist time{color:var(--sub);margin-right:8px;font-variant-numeric:tabular-nums}
.empty{color:var(--sub);padding:10px 0}
#toast{position:fixed;left:50%;bottom:calc(18px + env(safe-area-inset-bottom));transform:translateX(-50%);background:#222;color:#fff;padding:6px 12px;border-radius:8px;opacity:0;transition:opacity .2s;pointer-events:none}
#toast.show{opacity:.92}
</style></head><body><main>
<header><h1>UniFi 재실</h1><span class="meta" id="meta">불러오는 중…</span></header>
<section class="card"><div class="sum">
<div><span>재실 현황</span><b id="summary">-</b></div>
<div><span>연결</span><b id="conn">-</b></div>
</div></section>
<section class="card" id="people"><h2>등록된 사람</h2><div class="hint">이름을 누르면 이름 변경 · 체크를 풀면 등록 해제</div></section>
<section class="card"><h2>접속 중인 단말<span class="seg"><button id="vMobile" class="on">휴대폰만</button><button id="vAll">전체</button></span></h2>
<div class="tools"><span class="meta">체크하면 등록:</span><select id="target"></select><button class="small" id="refresh">새로고침</button></div>
<div id="clients"></div></section>
<section class="card" id="history"><h2>최근 기록</h2></section>
</main><div id="toast"></div>
<script>
const $=id=>document.getElementById(id);
const arr=v=>Array.isArray(v)?v:Object.values(v||{});
let view=localStorage.getItem("view")||"mobile",S=null,busy=false;
const esc=s=>String(s??"").replace(/[&<>"]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;"}[c]));
function toast(t){const e=$("toast");e.textContent=t;e.classList.add("show");clearTimeout(e._t);e._t=setTimeout(()=>e.classList.remove("show"),1800)}
async function load(){if(busy)return;try{const r=await fetch("api/state",{cache:"no-store"});S=await r.json();render()}catch(e){$("meta").textContent="허브에 연결할 수 없음"}}
async function act(body,msg){busy=true;try{const r=await fetch("api/action",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify(body)});const j=await r.json();toast(j.ok?msg:("실패: "+(j.error||"")))}catch(e){toast("실패: 허브 연결 오류")}busy=false;setTimeout(load,600)}
function devRow(d,checked,onchange){const id="c"+d.mac.replace(/:/g,"");return `<div class="row"><label><input type="checkbox" id="${id}" ${checked?"checked":""} data-mac="${d.mac}" data-k="${onchange}"><span class="txt"><div class="mac">${d.mac}</div><div class="name">${esc(d.name||"이름 없음")}</div></span></label>${d.online===false?'<span class="off">미접속</span>':""}</div>`}
function render(){
 $("meta").textContent=`v${S.version} · ${S.time} 기준`;
 $("summary").textContent=S.summary||"-";$("conn").textContent=S.connection||"-";
 const people=arr(S.people);
 $("people").innerHTML=$("people").firstElementChild.outerHTML+$("people").children[1].outerHTML+(people.length?people.map(p=>`<div class="person"><div class="phead"><button class="pname" data-key="${esc(p.key)}" data-name="${esc(p.name)}">${esc(p.name)}</button><span class="badge ${p.present?"home":""}">${p.present?"재실":"외출"}</span></div>${arr(p.devices).map(d=>devRow(d,true,"un")).join("")}</div>`).join(""):'<div class="empty">아래 목록에서 단말을 체크해 등록하세요</div>');
 const sel=$("target"),cur=sel.value||"new";
 sel.innerHTML='<option value="new">새 재실 장치로</option>'+people.map(p=>`<option value="${esc(p.key)}">${esc(p.name)}에 추가</option>`).join("");
 sel.value=[...sel.options].some(o=>o.value===cur)?cur:"new";
 const cl=arr(S.clients).filter(c=>view==="all"||c.mobile);
 const hidden=arr(S.clients).length-cl.length;
 $("clients").innerHTML=(cl.length?cl.map(c=>devRow(c,false,"reg")).join(""):'<div class="empty">표시할 단말이 없습니다</div>')+(hidden?`<div class="empty">휴대폰이 아닌 단말 ${hidden}개 숨김</div>`:"");
 $("vMobile").classList.toggle("on",view==="mobile");$("vAll").classList.toggle("on",view==="all");
 const h=arr(S.history);
 $("history").innerHTML=$("history").firstElementChild.outerHTML+(h.length?h.slice(0,30).map(l=>{const m=l.match(/^(\S+ \S+) (.*)$/);return `<div class="hist"><time>${esc(m?m[1]:"")}</time>${esc(m?m[2]:l)}</div>`}).join(""):'<div class="empty">기록 없음</div>');
}
document.addEventListener("change",e=>{const t=e.target;if(t.type!=="checkbox")return;const mac=t.dataset.mac;
 if(t.dataset.k==="un"){if(!confirm(mac+" 등록을 해제할까요?\n(그 사람의 마지막 단말이면 재실 장치도 삭제됩니다)")){t.checked=true;return}act({action:"unregister",mac},"등록 해제됨")}
 else{act({action:"register",mac,target:$("target").value},"등록됨")}});
document.addEventListener("click",e=>{const b=e.target.closest(".pname");if(!b)return;const n=prompt("새 이름",b.dataset.name);if(n&&n.trim()&&n!==b.dataset.name)act({action:"rename",key:b.dataset.key,name:n.trim()},"이름 변경됨")});
$("vMobile").onclick=()=>{view="mobile";localStorage.setItem("view",view);render()};
$("vAll").onclick=()=>{view="all";localStorage.setItem("view",view);render()};
$("refresh").onclick=()=>act({action:"refresh"},"새로고침 완료");
load();setInterval(load,10000);document.addEventListener("visibilitychange",()=>{if(!document.hidden)load()});
</script></body></html>]==]

local function web_state(driver, parent)
  local found = last_found[parent.id] or {}
  local people = {}
  for _, e in ipairs(get_registry(parent)) do
    local child = find_child(driver, parent, e.key)
    local devs = {}
    for _, m in ipairs(e.macs or {}) do
      table.insert(devs, { mac = mac_text(m), online = found[m] ~= nil,
        name = (found[m] and found[m].name) or (e.names and e.names[m]) or "" })
    end
    table.insert(people, { key = e.key, name = display_name(driver, parent, e), devices = devs,
      present = (child ~= nil and current_presence(child) == "present") })
  end
  local clients = {}
  for mac, info in pairs(found) do
    if info.wireless ~= false and not registry_find_mac(parent, mac) then
      table.insert(clients, { mac = mac_text(mac), name = info.name or "", mobile = is_mobile(mac, info.name) })
    end
  end
  table.sort(clients, function(a, b)
    if (a.name ~= "") ~= (b.name ~= "") then return a.name ~= "" end
    if a.name ~= b.name then return a.name:lower() < b.name:lower() end
    return a.mac < b.mac
  end)
  return {
    version = VERSION, time = now_text("%H:%M:%S"),
    summary = parent:get_field("shown_status_summary") or "-",
    connection = parent:get_field("shown_status_connection") or "-",
    people = people, clients = clients, history = get_json_field(parent, "history_json"),
  }
end

local function web_action(driver, parent, req)
  local a = req.action
  if a == "refresh" then
    poll(driver, parent)
    return true
  elseif a == "rename" then
    return rename_entry(driver, parent, tostring(req.key or ""), req.name)
  end
  local mac = normalize_mac(req.mac)
  if not mac then return false, "MAC 형식 오류" end
  local ok, err
  if a == "register" then
    ok, err = register_mac(driver, parent, mac, req.target)
  elseif a == "unregister" then
    ok, err = unregister_mac(driver, parent, mac)
  else
    return false, "알 수 없는 요청"
  end
  if ok then parent.thread:call_with_delay(1, function() poll(driver, parent) end) end
  return ok, err
end

local function http_send(c, status, ctype, body)
  c:send(string.format("HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nCache-Control: no-store\r\n" ..
    "X-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n", status, ctype, #body) .. body)
end

local function web_route(driver, parent, method, path, headers, body)
  path = path:gsub("%?.*$", "")
  if method == "GET" and (path == "/" or path == "/index.html") then
    return "200 OK", "text/html; charset=utf-8", PAGE_HTML
  elseif method == "GET" and path == "/api/state" then
    return "200 OK", "application/json; charset=utf-8", json.encode(web_state(driver, parent))
  elseif method == "POST" and path == "/api/action" then
    if not tostring(headers["content-type"] or ""):find("application/json", 1, true) then
      return "415 Unsupported Media Type", "text/plain", "json only"
    end
    local okd, req = pcall(json.decode, body)
    if not okd or type(req) ~= "table" then return "400 Bad Request", "application/json", '{"ok":false,"error":"요청 형식 오류"}' end
    local ok, err = web_action(driver, parent, req)
    return "200 OK", "application/json; charset=utf-8", json.encode({ ok = ok and true or false, error = err })
  end
  return "404 Not Found", "text/plain", "not found"
end

local function web_client(driver, parent, c)
  c:settimeout(10)
  local line = c:receive("*l")
  if not line then c:close(); return end
  local method, path = line:match("^(%u+)%s+(%S+)")
  local headers = {}
  while true do
    local h = c:receive("*l")
    if not h or h == "" then break end
    local k, v = h:match("^([^:]+):%s*(.*)$")
    if k then headers[k:lower()] = v end
  end
  local body, len = "", tonumber(headers["content-length"] or "0") or 0
  if len > 0 and len <= 8192 then body = c:receive(len) or "" end
  local ok, status, ctype, out = pcall(web_route, driver, parent, method or "", path or "/", headers, body)
  if not ok then
    log.error("[UniFi] 웹페이지 오류: " .. tostring(status))
    status, ctype, out = "500 Internal Server Error", "text/plain", "error"
  end
  pcall(http_send, c, status, ctype, out)
  c:close()
end

local function start_web(driver, parent)
  if web_ports[parent.id] then return end
  -- 주소가 바뀌지 않도록: 지난번 포트 → 고정 후보 → 아무 포트 순서로 시도하고, 성공한 포트를 기억
  local tries = { WEB_PORT, 38099, 48099, 58099, 0 }
  local saved = tonumber(parent:get_field("web_port") or nil)
  if saved and saved > 0 then table.insert(tries, 1, saved) end
  local s
  for _, port in ipairs(tries) do
    do
      s = cosock.socket.tcp()
      pcall(function() s:setoption("reuseaddr", true) end)
      local ok, err = s:bind("0.0.0.0", port)
      if ok then break end
      log.warn(string.format("[UniFi] 관리 페이지 포트 %d 사용 불가: %s", port, tostring(err)))
      s:close()
      s = nil
    end
  end
  if not s then log.error("[UniFi] 관리 페이지를 열 수 없음"); return end
  s:listen(16)
  local _, port = s:getsockname()
  web_ports[parent.id] = tonumber(port)
  if saved and saved ~= tonumber(port) then
    add_history(parent, "관리 페이지 주소 변경 → 포트 " .. tostring(port))
  end
  parent:set_field("web_port", tonumber(port), { persist = true })
  log.info("[UniFi] 관리 페이지: " .. web_url(driver, parent))
  render_web_info(driver, parent)
  cosock.spawn(function()
    while true do
      local c, e = s:accept()
      if c then
        cosock.spawn(function() web_client(driver, parent, c) end, "unifi-web-client")
      elseif e ~= "timeout" then
        log.error("[UniFi] 관리 페이지 중단: " .. tostring(e))
        web_ports[parent.id] = nil
        render_web_info(driver, parent)
        return
      end
    end
  end, "unifi-web")
end

---------------------------------------------------------------------------
-- 핸들러
---------------------------------------------------------------------------
local function discovery_handler(driver, _, should_continue)
  local ctrl = find_controller(driver)
  if ctrl then
    -- 이미 있으면: 지워진 재실 장치를 다시 만들고, 온라인 처리 후 즉시 조회
    log.info("[UniFi] 컨트롤러 장치가 이미 있음 → 재실 장치 복구/재조회")
    sync_children(driver, ctrl)
    ensure_online(driver, ctrl)
    ctrl.thread:call_with_delay(5, function()
      ensure_online(driver, ctrl)
      poll(driver, ctrl)
    end)
    return
  end
  log.info("[UniFi] 컨트롤러 장치 생성")
  driver:try_create_device({
    type = "LAN",
    device_network_id = "unifi-presence-" .. tostring(os.time()),
    label = "UniFi 재실 컨트롤러",
    profile = PROFILE_CTRL,
    manufacturer = "Ubiquiti",
    model = "UniFi Presence Bridge",
    vendor_provided_label = "UniFi Presence Bridge",
  })
end

local function device_added(driver, device)
  ensure_caps()
  device:online()
  if is_child(device) then
    if current_presence(device) == nil then
      set_presence(device, false, "초기값")   -- 초기 상태: 외출 감지됨 (첫 조회에서 바로 갱신)
    end
    local parent = driver:get_device_info(device.parent_device_id)
    if parent then parent.thread:call_with_delay(2, function() poll(driver, parent) end) end
  end
end

local function device_init(driver, device)
  ensure_caps()
  device:online()
  clear_shown(device)   -- 드라이버 시작 시 화면 값을 모두 다시 보냄
  if is_child(device) then
    set_presence(device, current_presence(device) == "present", "드라이버 시작 시 보정")
    render_child(device)
    sync_child_name(driver, device)
    return
  end
  local loaded = {}
  for k in pairs(PROBE) do table.insert(loaded, k .. "=" .. tostring(CAP[k] ~= nil)) end
  table.sort(loaded)
  log.info(string.format("[UniFi] 컨트롤러 시작 (드라이버 v%s, 화면 capability: %s)", VERSION, table.concat(loaded, ", ")))
  start_web(driver, device)
  migrate_slots(driver, device)
  set_connection(device, "조회 대기 중")
  set_once(device, "status", "lastEvent", "-")
  ensure_online(driver, device)
  sync_children(driver, device)
  schedule(driver, device)
end

local function info_changed(driver, device, event, args)
  if is_child(device) then sync_child_name(driver, device); return end
  local old = (args and args.old_st_store and args.old_st_store.preferences) or {}
  local changed = false
  for k, v in pairs(device.preferences or {}) do
    if old[k] ~= v then
      changed = true
      if not (k == "apiKey" or k == "password" or k == "username") then
        log.info(string.format("[UniFi] 설정 변경: %s = %s", k, tostring(v)))
      end
    end
  end
  if not changed then return end
  log.info("[UniFi] 설정 변경됨 → 재적용")
  reset_runtime(device)
  sync_children(driver, device)
  schedule(driver, device)
end

local function device_removed(driver, device)
  if is_child(device) then
    -- 재실 장치를 앱에서 지우면 등록도 해제
    local key = device.parent_assigned_child_key or ""
    if key ~= ANYONE_KEY then
      local parent = driver:get_device_info(device.parent_device_id)
      if parent then
        local had = false
        for _, e in ipairs(get_registry(parent)) do if e.key == key then had = true end end
        if had then
          registry_remove_key(parent, key)
          add_history(parent, short_name(device.label) .. " 등록 해제")
        end
      end
    end
    return
  end
  if timers[device.id] then
    device.thread:cancel_timer(timers[device.id])
    timers[device.id] = nil
  end
  reset_runtime(device)
end

local function controller_of(driver, device)
  if is_child(device) then return driver:get_device_info(device.parent_device_id) end
  return device
end

local function refresh_handler(driver, device, command)
  local parent = controller_of(driver, device)
  if parent then
    log.info("[UniFi] 새로고침 요청: " .. tostring(device.label))
    ensure_online(driver, parent)
    poll(driver, parent)
  end
end

-- (예전 화면용) 입력·목록 명령은 무시하고 화면만 다시 맞춤
local function set_text_handler(driver, device, command) end
local function old_list_handler(driver, device, command)
  ensure_caps()
  device:set_field("shown_list_info", nil)
  render_web_info(driver, device)
end

---------------------------------------------------------------------------
local capability_handlers = {
  [capabilities.refresh.ID] = {
    [capabilities.refresh.commands.refresh.NAME] = refresh_handler,
  },
}
for _, key in ipairs({ "presence", "status" }) do
  if CUSTOM_IDS[key] then capability_handlers[CUSTOM_IDS[key]] = { setText = set_text_handler } end
end
if CUSTOM_IDS.list then
  local h = {}
  for _, c in ipairs({ "refreshList", "nextPage", "prevPage", "nextTarget", "toggleView" }) do h[c] = old_list_handler end
  for _, r in ipairs(ROWS) do h["toggle" .. r] = old_list_handler end
  capability_handlers[CUSTOM_IDS.list] = h
end

local unifi_driver = Driver("unifi-wifi-presence", {
  discovery = discovery_handler,
  lifecycle_handlers = {
    added       = device_added,
    init        = device_init,
    infoChanged = info_changed,
    removed     = device_removed,
  },
  capability_handlers = capability_handlers,
})

log.info(string.format("UniFi WiFi Presence driver v%s started", VERSION))
unifi_driver:run()
