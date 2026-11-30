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
local ROWS          = { "A", "B", "C", "D", "E", "F", "G", "H" }   -- 단말 목록 한 화면 행
local PAGE_SIZE     = #ROWS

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
-- 보조 단말(워치 등)은 주 단말(휴대폰)이 '보조 단말 인정 시간'(설정, 분) 안에 보였을 때만 재실 근거로 인정
local watchdogs  = {}  -- [parent.id] = 조회 감시 타이머
local last_poll  = {}  -- [parent.id] = 마지막 조회 시작 시각
local mac_seen   = {}  -- [parent.id] = { [mac] = 마지막으로 접속이 보인 시각 }
local FETCH_LIMIT = 45  -- 조회 한 번의 최대 대기(초). 넘으면 이번 조회는 포기 (장치 스레드가 멈추지 않도록)
local FAIL_AWAY_MIN = 600 -- 조회 실패로 외출 처리하기까지 최소 시간(초). 컨트롤러 재부팅·업데이트 중 오판 방지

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

-- 기본 조회 주기 (모두 재실일 때). 10초 미만 값은 기본값 15초로 (귀가 감지는 fastPoll 이 5초로 따로 처리)
local function base_interval(device)
  local v = tonumber(pref(device, "pollInterval", 15)) or 15
  if v < 10 then v = 15 end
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

-- 날짜 → 1970-01-01 기준 일수 (허브 시간대 설정과 무관하게 계산)
local function days_from_civil(y, m, d)
  y = (m <= 2) and (y - 1) or y
  local era = y // 400
  local yoe = y - era * 400
  local doy = (153 * (m + (m > 2 and -3 or 9)) + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  return era * 146097 + doe - 719468
end

-- 예전 버전의 "MM-DD HH:MM" 문구만 있으면 변경 시각(초)을 거기서 복원
local function change_ts(device)
  local ts = tonumber(device:get_field("last_change_ts") or nil)
  if ts then return ts end
  local mo, d, h, mi = tostring(device:get_field("last_change_text") or ""):match("^(%d%d)%-(%d%d) (%d%d):(%d%d)")
  if not mo then return nil end
  local now = os.time()
  local year = tonumber(os.date("!%Y", now + tz_offset_hours * 3600))
  for _, y in ipairs({ year, year - 1 }) do
    local t = days_from_civil(y, tonumber(mo), tonumber(d)) * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60
              - tz_offset_hours * 3600
    if t <= now + 60 then
      device:set_field("last_change_ts", t, { persist = true })
      return t
    end
  end
  return nil
end

-- 경과 시간: "35분째" / "1시간 4분째" / "2일 3시간째"
local function elapsed_text(sec)
  local m = math.max(0, sec) // 60
  if m < 1 then return "1분 미만" end
  if m < 60 then return m .. "분째" end
  local h = m // 60
  if h < 24 then return string.format("%d시간 %d분째", h, m % 60) end
  return string.format("%d일 %d시간째", h // 24, h % 24)
end

-- 재실 장치 화면: "외출 · 08:17부터" / "1시간 4분째"
local function render_child(device)
  migrate_change_text(device)
  local present = current_presence(device) == "present"
  local ts = change_ts(device)
  local status = LABEL[present]
  if ts then
    local fmt = (os.date("!%m-%d", ts + tz_offset_hours * 3600) == now_text("%m-%d")) and "%H:%M" or "%m-%d %H:%M"
    status = SHORT[present] .. " · " .. os.date("!" .. fmt, ts + tz_offset_hours * 3600) .. "부터"
  end
  set_once(device, "presence", "statusText", status)
  local err = device:get_field("shown_error")
  set_once(device, "presence", "lastChanged", err and "조회 실패" or (ts and elapsed_text(os.time() - ts) or "-"))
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
    device:set_field("last_change_ts", os.time(), { persist = true })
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
-- 단말 목록 (행 스위치를 누르면 등록/해제)
--   등록된 단말이 먼저, 그다음 등록 안 된 무선 단말. 8행씩 페이지.
--   행 문구: "78:3F:4D:87:AD:4C" (줄바꿈) "[등록] 무석 아이폰 · 재실"
--   등록 방식: '새 재실 장치' 또는 '기존 사람에 단말 추가'(아이폰+워치를 한 사람으로)
--   보기: 휴대폰·워치·태블릿만 / 전체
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

-- 등록 이름 (앱에서 장치 이름을 바꾸면 sync_child_name 이 갱신)
local function display_name(driver, parent, e)
  if e.name and e.name ~= "" then return e.name end
  local child = e.key and find_child(driver, parent, e.key)
  if child then return short_name(child.label) end
  return "이름 없음"
end

local PRIMARY_MODE = "primary"   -- 등록 방식 '주 단말 지정': 등록된 단말 행을 누르면 그 사람의 기준 단말로

local function target_entry(parent)
  local t = parent:get_field("reg_target")
  if not t or t == "new" or t == PRIMARY_MODE then return nil end
  for _, e in ipairs(get_registry(parent)) do if e.key == t then return e end end
  return nil
end

local CONFIRM_SECONDS = 10
local confirm_until = {}   -- [parent.id] = { mac = , t = } 등록 해제 확인 대기

local function view_mode(parent) return parent:get_field("list_view") or "mobile" end

-- 목록 스냅샷 만들기 (행 번호가 갑자기 바뀌지 않도록 버튼/등록 때만 새로 만듦)
local function build_pick_list(driver, parent, keep_page)
  local items, seen = {}, {}
  for _, e in ipairs(get_registry(parent)) do
    for _, m in ipairs(e.macs or {}) do
      table.insert(items, { mac = m })
      seen[m] = true
    end
  end
  local only_mobile = view_mode(parent) == "mobile"
  local cands, hidden = {}, 0
  for mac, info in pairs(last_found[parent.id] or {}) do
    if not seen[mac] and info.wireless ~= false then
      if only_mobile and not is_mobile(mac, info.name) then
        hidden = hidden + 1
      else
        table.insert(cands, { mac = mac, name = info.name or "" })
      end
    end
  end
  table.sort(cands, function(a, b)
    if (a.name ~= "") ~= (b.name ~= "") then return a.name ~= "" end   -- 이름 있는 단말 먼저
    if a.name ~= b.name then return a.name:lower() < b.name:lower() end
    return a.mac < b.mac
  end)
  for _, c in ipairs(cands) do table.insert(items, c) end
  set_json_field(parent, "picklist_json", items)
  parent:set_field("pick_hidden", hidden, { persist = true })
  if not keep_page then parent:set_field("pick_page", 1, { persist = true }) end
  log.info(string.format("[UniFi] 단말 목록: 등록 단말 %d · 후보 %d · 숨김 %d", #items - #cands, #cands, hidden))
end

local function render_pick_page(driver, parent)
  if not CAP.list then return end
  local items = get_json_field(parent, "picklist_json")
  local pages = math.max(1, math.ceil(#items / PAGE_SIZE))
  local page = math.min(tonumber(parent:get_field("pick_page") or nil) or 1, pages)
  set_once(parent, "list", "info", string.format("%d/%d쪽 · 등록 %d명 · v%s", page, pages, #get_registry(parent), VERSION))
  local t = target_entry(parent)
  local primary_mode = parent:get_field("reg_target") == PRIMARY_MODE
  set_once(parent, "list", "target", primary_mode and "주 단말 지정" or (t and (display_name(driver, parent, t) .. "에 추가") or "새 재실 장치"))
  local hidden = tonumber(parent:get_field("pick_hidden") or nil) or 0
  set_once(parent, "list", "view", view_mode(parent) == "mobile"
    and string.format("휴대폰만 (%d개 숨김)", hidden) or "전체 단말")
  local found = last_found[parent.id] or {}
  for i, r in ipairs(ROWS) do
    local it = items[(page - 1) * PAGE_SIZE + i]
    local text = "-"
    if it then
      local e = registry_find_mac(parent, it.mac)
      local uname = (found[it.mac] and found[it.mac].name) or (e and e.names and e.names[it.mac])
                    or (it.name ~= "" and it.name) or nil
      local line2
      if e then
        local owner = display_name(driver, parent, e)
        line2 = "[등록] " .. owner
        if uname and uname ~= owner then line2 = line2 .. " · " .. uname end
        if (e.macs or {})[1] ~= it.mac then
          line2 = line2 .. (primary_mode and " · 보조 (누르면 주 단말로)" or " · 보조")
        elseif primary_mode and #(e.macs or {}) > 1 then
          line2 = line2 .. " · 주 단말"
        end
        local child = find_child(driver, parent, e.key)
        if child then line2 = line2 .. " · " .. SHORT[current_presence(child) == "present"] end
        if not found[it.mac] then
          local t = (mac_seen[parent.id] or {})[it.mac]
          line2 = line2 .. (t and (" (미접속 " .. os.date("!%H:%M", t + tz_offset_hours * 3600) .. "부터)") or " (미접속)")
        end
        local c = confirm_until[parent.id]
        if not primary_mode and c and c.mac == it.mac and os.time() <= c.t then line2 = "한 번 더 누르면 등록 해제 (" .. owner .. ")" end
      else
        line2 = uname or "이름 없음"
      end
      text = mac_text(it.mac) .. "\n" .. line2
    end
    set_once(parent, "list", "text" .. r, text)
  end
end

-- 앱에서 재실 장치 이름을 바꾸면 등록 목록 이름도 바꿈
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
  if changed then
    save_registry(parent, reg)
    render_pick_page(driver, parent)
  end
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
  last_poll[parent.id] = os.time()
  tz_offset_hours = tonumber(pref(parent, "tzOffset", 9)) or 9

  -- 조회는 별도 작업으로 돌리고 최대 FETCH_LIMIT 초만 기다림 (응답이 멈춰도 다음 조회가 막히지 않게)
  local tx, rx = cosock.channel.new()
  cosock.spawn(function()
    local r = table.pack(pcall(fetch_clients, parent))
    pcall(function() tx:send(r) end)
  end, "unifi-fetch")
  rx:settimeout(FETCH_LIMIT)
  local r = rx:receive()
  local ok, found, err, info
  if r then
    ok, found, err, info = r[1], r[2], r[3], r[4]
  else
    ok, found, err = true, nil, "응답 없음(" .. FETCH_LIMIT .. "초 초과)"
    sessions[parent.id] = nil
  end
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

    -- 감지할 수 없는 상태가 '외출 판정 지연'(최소 10분) 이상 이어지면 외출 처리
    if not (pref(parent, "failAway", true) and failing_for >= math.max(away_delay, FAIL_AWAY_MIN)) then return end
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
    set_connection(parent, "정상 " .. now_text("%H:%M"))
    log.info("[UniFi] 조회 성공: " .. tostring(info))

    for _, m in ipairs(list) do
      local child = find_child(driver, parent, m.key)
      if child then
        local marks, connected = {}, false
        local seen = mac_seen[parent.id] or {}
        mac_seen[parent.id] = seen
        local primary = m.macs[1]
        local primary_on = primary ~= nil and found[primary] ~= nil
        if primary_on then child:set_field("primary_seen", now, { persist = true }) end
        local psince = now - (child:get_field("primary_seen") or 0)
        local grace_min = tonumber(pref(parent, "secondaryGrace", 30)) or 30
        local secondary_ok = psince < grace_min * 60
        local why = "단말 접속"
        for i, mac in ipairs(m.macs) do
          local on = found[mac] ~= nil
          if on then seen[mac] = now end
          if i == 1 then
            connected = connected or on
          elseif on and not primary_on then
            if secondary_ok then
              connected = true
              why = string.format("보조 단말 접속 (주 단말 %d분 전 확인)", psince // 60)
            else
              why = grace_min > 0 and string.format("주 단말 미접속 %d분 넘음 → 보조 단말 무시", grace_min)
                    or "보조 단말 인정 안 함(설정 0분)"
            end
          end
          table.insert(marks, mac .. (i > 1 and "(보조)" or "") .. (on and " 접속" or " 미접속"))
        end

        local present, reason
        if connected then
          child:set_field("last_seen", now, { persist = true })
          present, reason = true, why
        else
          local last = child:get_field("last_seen") or 0
          local gone = now - last
          if current_presence(child) == "present" and gone < away_delay then
            present, reason = true, string.format("미접속 %d초, %d초 후 외출 처리", gone, away_delay - gone)
          else
            present, reason = false, (why ~= "단말 접속") and why or "등록 단말 모두 미접속"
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
  for _, d in ipairs(children_of(driver, parent)) do render_child(d) end   -- 경과 시간 갱신 (분 단위로만 바뀜)
  render_pick_page(driver, parent)   -- 등록 단말의 재실/외출 문구 갱신

  -- 외출자가 있으면 짧은 주기로 조회해 귀가를 빨리 감지
  if found then
    local base = base_interval(parent)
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
  set_timer(driver, parent, base_interval(parent))
  -- 감시: 조회가 멈췄으면(타이머 소실 등) 다시 시작
  --   장치 스레드가 멈춘 경우에도 동작하도록 드라이버 스레드에서 돌림
  if watchdogs[parent.id] then driver:cancel_timer(watchdogs[parent.id]) end
  watchdogs[parent.id] = driver:call_on_schedule(60, function()
    local base = base_interval(parent)
    local idle = os.time() - (last_poll[parent.id] or 0)
    if idle > math.max(120, base * 4) then
      log.warn(string.format("[UniFi] 조회가 %d초 동안 없음 → 조회 재시작", idle))
      polling[parent.id] = nil
      set_timer(driver, parent, base)
      poll(driver, parent)
    end
  end, "unifi-watchdog")
  parent.thread:call_with_delay(2, function()
    poll(driver, parent)
    build_pick_list(driver, parent, true)
    render_pick_page(driver, parent)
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
          build_pick_list(driver, parent, true)
          render_pick_page(driver, parent)
        end
      end
    end
    return
  end
  if timers[device.id] then
    device.thread:cancel_timer(timers[device.id])
    timers[device.id] = nil
  end
  if watchdogs[device.id] then
    driver:cancel_timer(watchdogs[device.id])
    watchdogs[device.id] = nil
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

-- (예전 화면용) 입력 명령은 무시
local function set_text_handler(driver, device, command) end

local function relist(driver, device, keep_page)
  build_pick_list(driver, device, keep_page)
  render_pick_page(driver, device)
end

-- [목록 새로고침]
local function refresh_list_handler(driver, device, command)
  ensure_caps()
  poll(driver, device)
  relist(driver, device, false)
end

-- [다음 목록] / [이전 목록]
local function move_page(driver, device, step)
  ensure_caps()
  local items = get_json_field(device, "picklist_json")
  local pages = math.max(1, math.ceil(#items / PAGE_SIZE))
  local page = ((tonumber(device:get_field("pick_page") or nil) or 1) - 1 + step) % pages + 1
  device:set_field("pick_page", page, { persist = true })
  log.info(string.format("[UniFi] 단말 목록 %d/%d쪽", page, pages))
  render_pick_page(driver, device)
end

-- [등록 방식 바꾸기] 새 재실 장치 → 사람1에 추가 → 사람2에 추가 → …
local function next_target_handler(driver, device, command)
  ensure_caps()
  local opts = { "new" }
  local multi = false
  for _, e in ipairs(get_registry(device)) do
    table.insert(opts, e.key)
    if #(e.macs or {}) > 1 then multi = true end
  end
  if multi then table.insert(opts, PRIMARY_MODE) end   -- 단말이 2개 이상인 사람이 있을 때만
  local cur, idx = device:get_field("reg_target") or "new", 1
  for i, k in ipairs(opts) do if k == cur then idx = i end end
  device:set_field("reg_target", opts[idx % #opts + 1], { persist = true })
  render_pick_page(driver, device)
end

-- [보기 전환] 휴대폰만 ↔ 전체
local function toggle_view_handler(driver, device, command)
  ensure_caps()
  device:set_field("list_view", view_mode(device) == "mobile" and "all" or "mobile", { persist = true })
  relist(driver, device, false)
end

-- 행 스위치: 등록 안 된 단말이면 등록, 등록된 단말이면 해제
local function toggle_row(driver, device, r)
  ensure_caps()
  local items = get_json_field(device, "picklist_json")
  local page = tonumber(device:get_field("pick_page") or nil) or 1
  local it = items[(page - 1) * PAGE_SIZE + (string.byte(r) - 64)]
  device:set_field("shown_list_text" .. r, nil)   -- 앱 표시를 실제 값으로 다시 맞춤
  if not it then render_pick_page(driver, device); return end

  local info = (last_found[device.id] or {})[it.mac] or {}
  local uname = (info.name and info.name ~= "") and info.name or ("단말 " .. mac_text(it.mac):sub(-8))
  local reg = get_registry(device)
  local e = registry_find_mac(device, it.mac)

  if device:get_field("reg_target") == PRIMARY_MODE then
    -- 주 단말 지정: 등록된 보조 단말을 그 사람의 첫 번째(기준) 단말로 옮김. 등록 안 된 단말은 무시
    if e and (e.macs or {})[1] ~= it.mac then
      for _, x in ipairs(reg) do
        if x.key == e.key then
          local order = { it.mac }
          for _, m in ipairs(x.macs or {}) do if m ~= it.mac then table.insert(order, m) end end
          x.macs = order
        end
      end
      save_registry(device, reg)
      local child = find_child(driver, device, e.key)
      if child and (last_found[device.id] or {})[it.mac] then child:set_field("primary_seen", os.time(), { persist = true }) end
      local owner = display_name(driver, device, e)
      log.info(string.format("[UniFi] %s 주 단말 변경: %s (%s)", owner, uname, it.mac))
      add_history(device, owner .. " 주 단말 → " .. uname)
      relist(driver, device, true)
      poll(driver, device)
    else
      render_pick_page(driver, device)
    end
    return
  end

  if e then
    -- 실수로 지우지 않도록: 10초 안에 한 번 더 눌러야 해제
    local c = confirm_until[device.id]
    if not (c and c.mac == it.mac and os.time() <= c.t) then
      confirm_until[device.id] = { mac = it.mac, t = os.time() + CONFIRM_SECONDS }
      render_pick_page(driver, device)
      device.thread:call_with_delay(CONFIRM_SECONDS + 1, function()
        device:set_field("shown_list_text" .. r, nil)
        render_pick_page(driver, device)
      end)
      return
    end
    confirm_until[device.id] = nil
    for i, x in ipairs(reg) do
      if x.key == e.key then
        local rest = {}
        for _, m in ipairs(x.macs or {}) do if m ~= it.mac then table.insert(rest, m) end end
        local child = find_child(driver, device, x.key)
        local owner = child and short_name(child.label) or x.name
        if #rest == 0 then
          table.remove(reg, i)
          save_registry(device, reg)
          if device:get_field("reg_target") == x.key then device:set_field("reg_target", "new", { persist = true }) end
          log.info(string.format("[UniFi] 재실 단말 해제: %s (%s)", tostring(owner), it.mac))
          add_history(device, tostring(owner) .. " 등록 해제")
          if child then driver:try_delete_device(child.id) end
        else
          x.macs = rest
          if x.names then x.names[it.mac] = nil end
          save_registry(device, reg)
          log.info(string.format("[UniFi] %s 에서 단말 제거: %s", tostring(owner), it.mac))
          add_history(device, tostring(owner) .. " 단말 제거 " .. mac_text(it.mac):sub(-5))
        end
        break
      end
    end
  else
    local t = target_entry(device)
    if t then
      for _, x in ipairs(reg) do
        if x.key == t.key then
          table.insert(x.macs, it.mac)
          x.names = x.names or {}
          x.names[it.mac] = uname
        end
      end
      save_registry(device, reg)
      local owner = display_name(driver, device, t)
      log.info(string.format("[UniFi] %s 에 단말 추가: %s (%s)", owner, uname, it.mac))
      add_history(device, owner .. " 에 " .. uname .. " 추가")
    else
      local key, n = REG_PREFIX .. it.mac, 1
      local used = {}
      for _, x in ipairs(reg) do used[x.key] = true end
      while used[key] do n = n + 1; key = REG_PREFIX .. it.mac .. "#" .. n end
      table.insert(reg, { key = key, macs = { it.mac }, name = uname, names = { [it.mac] = uname } })
      save_registry(device, reg)
      log.info(string.format("[UniFi] 재실 단말 등록: %s (%s)", uname, it.mac))
      add_history(device, uname .. " 등록")
      create_child(driver, device, key, "재실 - " .. uname)
    end
  end
  relist(driver, device, true)
  poll(driver, device)   -- 재실 현황 즉시 갱신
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
  local h = {
    refreshList = refresh_list_handler,
    nextPage    = function(driver, device) move_page(driver, device, 1) end,
    prevPage    = function(driver, device) move_page(driver, device, -1) end,
    nextTarget  = next_target_handler,
    toggleView  = toggle_view_handler,
  }
  for _, r in ipairs(ROWS) do
    h["toggle" .. r] = function(driver, device, command) toggle_row(driver, device, r) end
  end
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
