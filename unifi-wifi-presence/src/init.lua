-- UniFi WiFi Presence - SmartThings Edge Driver
-- UniFi 컨트롤러에 접속된 클라이언트(MAC) 목록을 주기적으로 조회해
-- 등록된 휴대폰이 접속되어 있으면 "재실", 일정 시간 끊겨 있으면 "외출"로 표시합니다.
--
-- 재실 단말 등록 방법 2가지
--   1) 컨트롤러 설정의 '사람 N MAC' 칸에 직접 입력 (한 사람이 단말 여러 개 가능)
--   2) 컨트롤러 화면에서 [접속 단말 목록 불러오기] → 번호 입력 → 재실 장치 자동 생성
--
-- 화면 표시: 모든 항목은 한 줄 전체 폭(textField)으로, 한 항목 = 한 줄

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

local MAC_SLOTS     = { "mac1", "mac2", "mac3", "mac4", "mac5", "mac6" }
local ANYONE_KEY    = "anyone"
local REG_PREFIX    = "dev:"   -- 목록에서 등록한 단말의 자식 장치 키 접두어
local PROFILE_CTRL  = "unifi-controller"
local PROFILE_CHILD = "unifi-presence"
local HISTORY_MAX   = 50     -- 컨트롤러에 보관할 이력 개수
local STALE_SECONDS = 300    -- 클래식 API: 마지막 통신이 이보다 오래된 단말은 미접속으로 간주
local ROW_TEXT_MAX  = 40     -- 한 줄에 표시할 최대 글자 수
local PAGE_SIZE     = 10     -- 접속 단말 목록 한 화면 행 수

local DEVICE_ROWS  = { "rowA", "rowB", "rowC", "rowD", "rowE", "rowF", "rowG", "rowH" }
local HISTORY_ROWS = { "rowA", "rowB", "rowC", "rowD", "rowE", "rowF", "rowG", "rowH", "rowI", "rowJ" }
local CLIENT_ROWS  = HISTORY_ROWS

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

---------------------------------------------------------------------------
-- 유틸
---------------------------------------------------------------------------
local function normalize_mac(s)
  if type(s) ~= "string" then return nil end
  local hex = s:lower():gsub("[^0-9a-f]", "")
  if #hex ~= 12 then return nil end
  return (hex:gsub("(%x%x)", "%1:"):sub(1, 17))
end

-- "aa:bb:..., 11-22-..., aabbcc..." → { "aa:bb:...", ... } (한 사람의 여러 단말)
local function parse_macs(s, quiet)
  local list = {}
  if type(s) ~= "string" then return list end
  for token in s:gmatch("[^,;/%s]+") do
    local m = normalize_mac(token)
    if m then
      table.insert(list, m)
    elseif not quiet then
      log.warn("[UniFi] MAC 형식 오류(무시): " .. token)
    end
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

local function short_mac(m) return m:sub(-8):upper() end   -- "DD:EE:FF"

-- 장치 이름에서 '재실 - ' 접두어를 빼서 짧게
local function short_name(label)
  return (tostring(label or ""):gsub("^재실 %- ", ""))
end

-- 영구 저장소는 표(table)를 대리 객체로 감싸 #/ipairs 가 동작하지 않으므로 JSON 문자열로 저장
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
--   presence : 재실 장치   (presence, statusText, lastChanged / setText)
--   status   : 컨트롤러 현황 (summary, connection, lastEvent / setText)
--   devices  : 등록 단말 8행 (rowA~rowH / setText)
--   history  : 재실 기록 10행 (rowA~rowJ / setText)
--   clients  : 접속 단말 목록 (info, rowA~rowJ, pickNumber, pickResult / loadClients, nextPage, registerClient, setText)
---------------------------------------------------------------------------
local CUSTOM_IDS = {}
do
  local ok, ids = pcall(require, "custom_ids")
  if ok and type(ids) == "table" then CUSTOM_IDS = ids end
end
local CAP = {}   -- 실행 중 불러온 capability 객체

-- 커스텀 capability 는 드라이버 실행 중(코루틴 안)에 불러와야 정의를 제대로 받는다.
-- 정의를 못 받으면 라이브러리가 빈 껍데기(placeholder)를 돌려주므로, 속성이 실제로 있는지 확인한다.
local PROBE = { presence = "statusText", status = "summary", devices = "rowA", history = "rowA", clients = "info" }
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
local function emit_attr(device, cap, attr, value, force)
  if not cap then return end
  if type(value) == "string" then value = utf8_cut(value, 100) end
  local ok, err = pcall(function()
    if force then
      device:emit_event(cap[attr](value, { state_change = true }))
    else
      device:emit_event(cap[attr](value))
    end
  end)
  if not ok then log.warn(string.format("[UniFi] %s.%s 표시 실패: %s", device.label, attr, tostring(err))) end
end

-- 같은 값이면 다시 보내지 않음 (기록 탭이 지저분해지지 않도록)
local function set_once(device, capkey, attr, value)
  local cap = CAP[capkey]
  if not cap then return end
  value = utf8_cut(tostring(value), ROW_TEXT_MAX + 20)
  local field = "shown_" .. capkey .. "_" .. attr
  if device:get_field(field) == value then return end
  device:set_field(field, value)
  emit_attr(device, cap, attr, value)
end

-- 화면 캐시를 비워 다음 갱신 때 모든 값을 다시 보내게 함
local function clear_shown(device)
  for _, capkey in ipairs({ "presence", "status", "devices", "history", "clients" }) do
    for _, attr in ipairs({ "statusText", "lastChanged", "summary", "connection", "lastEvent", "info", "pickResult",
                            "rowA", "rowB", "rowC", "rowD", "rowE", "rowF", "rowG", "rowH", "rowI", "rowJ" }) do
      device:set_field("shown_" .. capkey .. "_" .. attr, nil)
    end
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
-- 재실 장치 표시
---------------------------------------------------------------------------
-- 이전 버전 형식("🏠 재실 감지됨 · 2026-11-29 00:43:06")을 새 형식("11-29 00:43:06 재실 감지됨")으로
local function migrate_change_text(device)
  local t = device:get_field("last_change_text")
  if type(t) ~= "string" then return end
  local label, y, rest = t:match("(%S+ %S+) · (%d%d%d%d)%-(%d%d%-%d%d %d%d:%d%d:%d%d)")
  if label then
    device:set_field("last_change_text", rest .. " " .. label, { persist = true })
  end
end

local function render_child(device)
  migrate_change_text(device)
  local present = current_presence(device) == "present"
  set_once(device, "presence", "statusText", LABEL[present])
  local err = device:get_field("shown_error")
  if err then
    set_once(device, "presence", "lastChanged", "조회 실패: " .. err)
  else
    set_once(device, "presence", "lastChanged", device:get_field("last_change_text") or "-")
  end
end

-- 재실/외출 반영. 실제로 상태가 바뀌었으면 true 반환
-- 표준 presenceSensor 와 앱 표시용 커스텀 값을 각각 확인해, 둘 중 하나라도 다르면 다시 보낸다
local function set_presence(device, present, reason)
  local std        = present and "present" or "not present"
  local want       = present and "present" or "away"
  local std_ok     = current_presence(device) == std
  local display_ok = (CAP.presence == nil) or (current_status(device) == want)
  if std_ok and display_ok then return false end

  local when = now_text("%m-%d %H:%M:%S")
  if std_ok then
    log.info(string.format("[UniFi] %s 화면 표시 보정 → %s", device.label, LABEL[present]))
  else
    log.info(string.format("[재실 기록] %s : %s (%s)%s", device.label, LABEL[present], when,
      reason and (" - " .. reason) or ""))
    device:set_field("last_change_text", when .. " " .. LABEL[present], { persist = true })
  end

  device:emit_event(present and capabilities.presenceSensor.presence.present()
                             or capabilities.presenceSensor.presence.not_present())
  device:set_field("shown_error", nil)
  emit_attr(device, CAP.presence, "presence", want)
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
-- 컨트롤러 표시 (현황 / 등록 단말 / 재실 기록)
---------------------------------------------------------------------------
local function set_connection(parent, text) set_once(parent, "status", "connection", text) end

-- 이전 버전 기록 문구 정리: "재실 - X → 🏠 재실 감지됨" → "X: 재실", 괄호 속 전체 MAC 제거, 아이콘 제거
local function clean_line(line)
  line = tostring(line)
  line = line:gsub(" → [^%s]+ 재실 감지됨", ": 재실"):gsub(" → [^%s]+ 외출 감지됨", ": 외출")
  line = line:gsub(" %(장치 삭제%)", ""):gsub(" %(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x%)", "")
  line = line:gsub("(%d%d:%d%d:%d%d) 재실 %- ", "%1 ")
  line = line:gsub("🏠 ", ""):gsub("🚶 ", ""):gsub("⚠ ", ""):gsub("✔ ", "")
  return line
end

local function migrate_history(parent)
  if parent:get_field("history_migrated") then return end
  local hist = get_json_field(parent, "history_json")
  for i, line in ipairs(hist) do hist[i] = clean_line(line) end
  set_json_field(parent, "history_json", hist)
  parent:set_field("history_migrated", true, { persist = true })
end

local function render_history(parent)
  migrate_history(parent)
  local hist = get_json_field(parent, "history_json")
  for i, attr in ipairs(HISTORY_ROWS) do
    set_once(parent, "history", attr, hist[i] or (i == 1 and "아직 기록 없음" or "-"))
  end
end

-- line: "11-29 01:12:30 무석 아이폰 재실"
local function add_history(parent, line)
  local hist = get_json_field(parent, "history_json")
  table.insert(hist, 1, line)
  while #hist > HISTORY_MAX do table.remove(hist) end
  set_json_field(parent, "history_json", hist)
  log.info("[이력] " .. line)
  if CAP.status then emit_attr(parent, CAP.status, "lastEvent", line, true) end   -- 컨트롤러 '기록' 탭에 누적
  parent:set_field("shown_status_lastEvent", line)
  render_history(parent)
end

-- rows: { "무석 아이폰 재실 87:AD:4C", ... }
local function render_devices(parent, rows)
  local n = #DEVICE_ROWS
  for i, attr in ipairs(DEVICE_ROWS) do
    local text = rows[i] or "-"
    if i == n and #rows > n then text = string.format("외 %d대 (재실 장치 목록에서 확인)", #rows - n + 1) end
    if i == 1 and #rows == 0 then text = "등록된 단말 없음 (아래 목록에서 번호로 등록)" end
    set_once(parent, "devices", attr, text)
  end
end

---------------------------------------------------------------------------
-- 목록에서 등록한 단말 (컨트롤러에 JSON 으로 저장)
---------------------------------------------------------------------------
local function get_registry(parent) return get_json_field(parent, "registry_json") end

local function registry_add(parent, mac, name)
  local reg = get_registry(parent)
  table.insert(reg, { mac = mac, name = name })
  set_json_field(parent, "registry_json", reg)
end

local function registry_remove(parent, mac)
  local reg, out = get_registry(parent), {}
  for _, e in ipairs(reg) do
    if e.mac ~= mac then table.insert(out, e) end
  end
  set_json_field(parent, "registry_json", out)
end

-- 재실 판정 대상 목록: 설정 슬롯 + 목록에서 등록한 단말
local function members(parent)
  local list = {}
  for i, key in ipairs(MAC_SLOTS) do
    local macs = parse_macs(pref(parent, key, ""), true)
    if #macs > 0 then
      table.insert(list, { key = key, macs = macs, label = "재실 - 사람 " .. i })
    end
  end
  for _, e in ipairs(get_registry(parent)) do
    table.insert(list, { key = REG_PREFIX .. e.mac, macs = { e.mac }, label = "재실 - " .. (e.name or e.mac) })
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
  for _, key in ipairs(MAC_SLOTS) do
    local raw = pref(parent, key, "")
    if raw ~= "" and #parse_macs(raw) == 0 then
      log.warn(string.format("[UniFi] %s 에 올바른 MAC이 없음: %s", key, raw))
    end
  end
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
-- 접속 단말 목록 → 번호로 재실 등록 (10행씩 페이지)
---------------------------------------------------------------------------
local function registered_macs(parent)
  local set = {}
  for _, m in ipairs(members(parent)) do
    for _, mac in ipairs(m.macs) do set[mac] = true end
  end
  return set
end

local function render_client_page(parent)
  local list = get_json_field(parent, "picklist_json")
  local pages = math.max(1, math.ceil(#list / PAGE_SIZE))
  local page = math.min(tonumber(parent:get_field("pick_page")) or 1, pages)
  local stamp = parent:get_field("picklist_time") or "-"
  if #list == 0 then
    set_once(parent, "clients", "info", parent:get_field("picklist_time") and "등록할 무선 단말 없음" or "[목록 불러오기]를 누르세요")
  else
    set_once(parent, "clients", "info", string.format("무선 %d대 · %d/%d쪽 · %s 기준", #list, page, pages, stamp))
  end
  for i, attr in ipairs(CLIENT_ROWS) do
    local idx = (page - 1) * PAGE_SIZE + i
    local it = list[idx]
    local text = "-"
    if it then
      text = string.format("%d. %s %s", idx, utf8_cut(it.name ~= "" and it.name or "이름 없음", 16), short_mac(it.mac))
    end
    set_once(parent, "clients", attr, text)
  end
end

-- 마지막 조회 결과로 번호 붙은 목록을 만들어 저장 (번호는 이 목록 기준으로 고정)
local function build_client_list(parent)
  local found = last_found[parent.id]
  if not found then return end
  local reg = registered_macs(parent)
  local items = {}
  for mac, info in pairs(found) do
    if not reg[mac] and info.wireless ~= false then
      table.insert(items, { mac = mac, name = info.name or "" })
    end
  end
  table.sort(items, function(a, b)
    if (a.name ~= "") ~= (b.name ~= "") then return a.name ~= "" end   -- 이름 있는 단말 먼저
    if a.name ~= b.name then return a.name:lower() < b.name:lower() end
    return a.mac < b.mac
  end)
  set_json_field(parent, "picklist_json", items)
  parent:set_field("picklist_time", now_text("%H:%M"), { persist = true })
  parent:set_field("pick_page", 1, { persist = true })
  log.info(string.format("[UniFi] 접속 단말 목록 갱신: 무선 %d대", #items))
  render_client_page(parent)
end

---------------------------------------------------------------------------
-- 조회(폴링)
---------------------------------------------------------------------------
local function poll(driver, parent)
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

    set_connection(parent, "조회 실패: " .. msg)
    for _, d in ipairs(children_of(driver, parent)) do show_error(d, msg) end

    -- 감지할 수 없는 상태가 '외출 판정 지연' 이상 이어지면 외출 처리
    if not (pref(parent, "failAway", true) and failing_for >= away_delay) then return end
    for _, m in ipairs(list) do
      local child = find_child(driver, parent, m.key)
      if child then
        if set_presence(child, false, "조회 실패 " .. failing_for .. "초") then
          add_history(parent, string.format("%s %s: 외출(조회 실패)", now_text("%m-%d %H:%M:%S"), short_name(child.label)))
        end
        table.insert(results, { present = false, row = string.format("%s: 외출 (조회 실패)", short_name(child.label)) })
      end
    end
  else
    if (fail_count[parent.id] or 0) > 0 then log.info("[UniFi] 조회 복구") end
    fail_count[parent.id] = 0
    first_fail[parent.id] = nil
    last_found[parent.id] = found
    for _, d in ipairs(children_of(driver, parent)) do clear_error(d) end
    local api = tostring(info):match("^(%a+) API") or "API"
    set_connection(parent, string.format("정상 (%s API, v%s)", api, VERSION))
    log.info("[UniFi] 조회 성공: " .. tostring(info))

    for _, m in ipairs(list) do
      local child = find_child(driver, parent, m.key)
      if child then
        local marks, connected, shown_mac = {}, false, short_mac(m.macs[1])
        for _, mac in ipairs(m.macs) do
          local on = found[mac] ~= nil
          if on and not connected then shown_mac = short_mac(mac) end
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
          add_history(parent, string.format("%s %s: %s", now_text("%m-%d %H:%M:%S"), short_name(child.label), SHORT[present]))
        end

        local extra = (present and not connected) and "(대기)" or ""
        local more = #m.macs > 1 and string.format(" 외%d", #m.macs - 1) or ""
        table.insert(results, { present = present,
          row = string.format("%s: %s%s %s%s", utf8_cut(short_name(child.label), 14), SHORT[present], extra, shown_mac, more) })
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
      add_history(parent, string.format("%s %s: %s", now_text("%m-%d %H:%M:%S"), short_name(any.label), SHORT[any_present]))
    end
  end

  -- 컨트롤러 화면
  local rows = {}
  for _, r in ipairs(results) do table.insert(rows, r.row) end
  render_devices(parent, rows)
  set_once(parent, "status", "summary", string.format("재실 %d / %d명", present_count, #results))
end

local function render_controller(parent)
  render_history(parent)   -- 이전 기록 문구 정리 포함
  set_once(parent, "status", "lastEvent", get_json_field(parent, "history_json")[1] or "-")
  render_client_page(parent)
  set_once(parent, "clients", "pickResult", parent:get_field("pick_result") or "번호를 입력하면 재실 장치로 등록")
end

local function schedule(driver, parent)
  if timers[parent.id] then
    parent.thread:cancel_timer(timers[parent.id])
    timers[parent.id] = nil
  end
  local interval = tonumber(pref(parent, "pollInterval", 15)) or 15
  timers[parent.id] = parent.thread:call_on_schedule(interval, function() poll(driver, parent) end, "unifi-poll")
  parent.thread:call_with_delay(2, function()
    poll(driver, parent)
    if #get_json_field(parent, "picklist_json") == 0 then build_client_list(parent) end
  end)
end

local function reset_runtime(parent)
  sessions[parent.id] = nil
  siteIds[parent.id] = nil
  useClassicWithKey[parent.id] = nil
  fail_count[parent.id] = nil
  first_fail[parent.id] = nil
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
      ensure_online(driver, ctrl)   -- 방금 다시 만든 장치까지 포함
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
    -- 새 재실 장치가 생기면 바로 조회
    local parent = driver:get_device_info(device.parent_device_id)
    if parent then parent.thread:call_with_delay(2, function() poll(driver, parent) end) end
  end
end

local function device_init(driver, device)
  ensure_caps()
  device:online()
  clear_shown(device)   -- 드라이버 시작 시 화면 값을 모두 다시 보냄
  if is_child(device) then
    -- 표준 값과 화면 표시값이 어긋나 있으면 맞춤
    set_presence(device, current_presence(device) == "present", "드라이버 시작 시 보정")
    render_child(device)
    return
  end
  local loaded = {}
  for k in pairs(PROBE) do table.insert(loaded, k .. "=" .. tostring(CAP[k] ~= nil)) end
  table.sort(loaded)
  log.info(string.format("[UniFi] 컨트롤러 시작 (드라이버 v%s, 화면 capability: %s)", VERSION, table.concat(loaded, ", ")))
  set_connection(device, "조회 대기 중 (v" .. VERSION .. ")")
  render_controller(device)
  if CAP.clients then emit_attr(device, CAP.clients, "pickNumber", 0) end
  ensure_online(driver, device)
  sync_children(driver, device)
  schedule(driver, device)
end

local function info_changed(driver, device, event, args)
  if is_child(device) then return end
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
    -- 목록에서 등록한 단말의 장치를 지우면 등록도 해제
    local key = device.parent_assigned_child_key or ""
    if key:sub(1, #REG_PREFIX) == REG_PREFIX then
      local parent = driver:get_device_info(device.parent_device_id)
      if parent then
        registry_remove(parent, key:sub(#REG_PREFIX + 1))
        add_history(parent, string.format("%s %s 등록 해제", now_text("%m-%d %H:%M:%S"), short_name(device.label)))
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

-- 표시 칸(textField)을 눌러 글자를 입력해도 무시하고 원래 값으로 되돌림
local function set_text_handler(driver, device, command)
  ensure_caps()
  clear_shown(device)
  if is_child(device) then
    render_child(device)
  else
    render_controller(device)
    poll(driver, device)
  end
end

-- [접속 단말 목록 불러오기]
local function load_clients_handler(driver, device, command)
  ensure_caps()
  log.info("[UniFi] 접속 단말 목록 불러오기")
  poll(driver, device)
  build_client_list(device)
end

-- [다음 목록 보기]
local function next_page_handler(driver, device, command)
  ensure_caps()
  local list = get_json_field(device, "picklist_json")
  local pages = math.max(1, math.ceil(#list / PAGE_SIZE))
  local page = (tonumber(device:get_field("pick_page")) or 1) % pages + 1
  device:set_field("pick_page", page, { persist = true })
  render_client_page(device)
end

local function set_pick_result(device, text)
  device:set_field("pick_result", text, { persist = true })
  device:set_field("shown_clients_pickResult", text)
  emit_attr(device, CAP.clients, "pickResult", text, true)
end

-- [재실로 등록할 번호] 입력
local function register_client_handler(driver, device, command)
  ensure_caps()
  local n = tonumber(command.args and command.args.number)
  local list = get_json_field(device, "picklist_json")
  emit_attr(device, CAP.clients, "pickNumber", n or 0)
  local it = n and list[math.floor(n)]
  if not it then
    set_pick_result(device, string.format("%s번 없음. 목록을 다시 불러오세요", tostring(n)))
    return
  end
  if registered_macs(device)[it.mac] then
    set_pick_result(device, string.format("이미 등록됨: %s", short_mac(it.mac)))
    return
  end
  local name = (it.name ~= nil and it.name ~= "") and it.name or ("단말 " .. short_mac(it.mac))
  registry_add(device, it.mac, name)
  log.info(string.format("[UniFi] 재실 단말 등록: %s (%s)", name, it.mac))
  add_history(device, string.format("%s %s 등록", now_text("%m-%d %H:%M:%S"), name))
  set_pick_result(device, string.format("%d번 '%s' 등록 완료", n, utf8_cut(name, 16)))
  create_child(driver, device, REG_PREFIX .. it.mac, "재실 - " .. name)
  build_client_list(device)   -- 등록한 단말은 목록에서 빠지므로 번호 다시 매김
end

---------------------------------------------------------------------------
local capability_handlers = {
  [capabilities.refresh.ID] = {
    [capabilities.refresh.commands.refresh.NAME] = refresh_handler,
  },
}
for _, key in ipairs({ "presence", "status", "devices", "history", "clients" }) do
  if CUSTOM_IDS[key] then
    capability_handlers[CUSTOM_IDS[key]] = { setText = set_text_handler }
  end
end
if CUSTOM_IDS.clients then
  local h = capability_handlers[CUSTOM_IDS.clients]
  h.loadClients    = load_clients_handler
  h.nextPage       = next_page_handler
  h.registerClient = register_client_handler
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
