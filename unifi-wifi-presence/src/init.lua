-- UniFi WiFi Presence - SmartThings Edge Driver
-- UniFi 컨트롤러에 접속된 클라이언트(MAC) 목록을 주기적으로 조회해
-- 등록된 휴대폰이 접속되어 있으면 "재실", 일정 시간 끊겨 있으면 "외출"로 표시합니다.

local Driver       = require "st.driver"
local capabilities = require "st.capabilities"
local log          = require "log"
local json         = require "st.json"
local cosock       = require "cosock"
local ltn12        = require "ltn12"
local VERSION      = require "unifi_presence_version"

local https = cosock.asyncify "ssl.https"
local http  = cosock.asyncify "socket.http"
pcall(function() http.TIMEOUT = 15; https.TIMEOUT = 15 end)

local MAC_SLOTS     = { "mac1", "mac2", "mac3", "mac4", "mac5", "mac6" }
local ANYONE_KEY    = "anyone"
local PROFILE_CTRL  = "unifi-controller"
local PROFILE_CHILD = "unifi-presence"
local HISTORY_MAX   = 30     -- 컨트롤러에 보관할 이력 개수
local STALE_SECONDS = 300    -- 클래식 API: 마지막 통신이 이보다 오래된 단말은 미접속으로 간주

local LABEL = { [true] = "🏠 재실 감지됨", [false] = "🚶 외출 감지됨" }
local SHORT = { [true] = "🏠 재실", [false] = "🚶 외출" }

-- 장치별 런타임 상태 (메모리)
local timers     = {}  -- [parent.id] = timer
local sessions   = {}  -- [parent.id] = { cookie=, csrf= }
local siteIds    = {}  -- [parent.id] = integration API site id
local useClassicWithKey = {} -- [parent.id] = true (integration API 미지원 시)
local polling    = {}  -- [parent.id] = 조회 시작 시각 (중복 조회 방지)
local fail_count = {}  -- [parent.id] = 연속 실패 횟수
local first_fail = {}  -- [parent.id] = 연속 실패가 시작된 시각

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

local function short_mac(m) return m:sub(-8) end   -- "dd:ee:ff"

---------------------------------------------------------------------------
-- 커스텀 capability (배포 워크플로가 custom_ids.lua 생성)
--   status_cap : 재실 장치용  (presence: present/away, lastChanged)
--   bridge_cap : 컨트롤러용   (summary, connection, devices, lastEvent, recent)
---------------------------------------------------------------------------
local status_cap, bridge_cap = nil, nil
local CUSTOM_IDS = {}
do
  local ok, ids = pcall(require, "custom_ids")
  if ok and type(ids) == "table" then CUSTOM_IDS = ids end
end

-- 커스텀 capability 는 드라이버 실행 중(코루틴 안)에 불러와야 정의를 제대로 받는다.
-- 정의를 못 받으면 라이브러리가 빈 껍데기(placeholder)를 돌려주므로, 속성이 실제로 있는지 확인한다.
local function load_cap(id, probe_attr)
  if not id then return nil end
  local ok, cap = pcall(function() return capabilities[id] end)
  if not ok or not cap then
    log.error("[UniFi] 커스텀 capability 로드 실패: " .. tostring(id) .. " " .. tostring(cap))
    return nil
  end
  local ok2, attr = pcall(function() return cap[probe_attr] end)
  if not ok2 or type(attr) ~= "table" then
    log.error(string.format("[UniFi] 커스텀 capability 정의 없음: %s (%s)", id, tostring(attr)))
    return nil
  end
  return cap
end

local function ensure_caps()
  if not status_cap then status_cap = load_cap(CUSTOM_IDS.presence_cap, "presence") end
  if not bridge_cap then bridge_cap = load_cap(CUSTOM_IDS.bridge_cap, "connection") end
end

local LIMITS = { summary = 100, connection = 200, devices = 500, lastEvent = 200, recent = 500, lastChanged = 100 }

-- 커스텀 문자열 속성 emit (실패해도 드라이버는 계속 동작)
local function emit_text(device, cap, attr, value, force)
  if not cap then return end
  value = utf8_cut(tostring(value), LIMITS[attr] or 100)
  local ok, err = pcall(function()
    if force then
      device:emit_event(cap[attr](value, { state_change = true }))
    else
      device:emit_event(cap[attr](value))
    end
  end)
  if not ok then log.warn(string.format("[UniFi] %s.%s 표시 실패: %s", device.label, attr, tostring(err))) end
end

local function current_presence(device)
  return device:get_latest_state("main", capabilities.presenceSensor.ID,
    capabilities.presenceSensor.presence.NAME)
end

local function current_status(device)
  if not status_cap then return nil end
  return device:get_latest_state("main", status_cap.ID, "presence")
end

-- 재실/외출 반영. 실제로 상태가 바뀌었으면 true 반환
-- 표준 presenceSensor 와 앱 표시용 커스텀 값을 각각 확인해,
-- 둘 중 하나라도 다르면 다시 보낸다 (화면이 '재실 감지됨'에 멈추는 문제 방지)
local function set_presence(device, present, reason)
  local std        = present and "present" or "not present"
  local want       = present and "present" or "away"
  local std_ok     = current_presence(device) == std
  local display_ok = (status_cap == nil) or (current_status(device) == want)
  if std_ok and display_ok then return false end

  local when = now_text()
  local text = LABEL[present] .. " · " .. when
  if std_ok then
    log.warn(string.format("[UniFi] %s 화면 표시 보정 → %s (표시값=%s)",
      device.label, LABEL[present], tostring(current_status(device))))
  else
    log.info(string.format("[재실 기록] %s : %s (%s)%s", device.label, LABEL[present], when,
      reason and (" - " .. reason) or ""))
  end

  device:emit_event(present and capabilities.presenceSensor.presence.present()
                             or capabilities.presenceSensor.presence.not_present())
  device:set_field("last_change_text", text, { persist = true })
  device:set_field("shown_error", nil)
  if status_cap then
    local ok, err = pcall(function() device:emit_event(status_cap.presence(want)) end)
    if not ok then log.error("[UniFi] 재실 표시값 전송 실패: " .. tostring(err)) end
    emit_text(device, status_cap, "lastChanged", text)
  end
  return not std_ok
end

-- 조회 실패 원인을 재실 장치 상세 화면('최근 변경')에 표시
local function show_error(device, msg)
  if not status_cap then return end
  if device:get_field("shown_error") == msg then return end
  device:set_field("shown_error", msg)
  emit_text(device, status_cap, "lastChanged", "⚠ 조회 실패: " .. msg)
end

-- 오류가 해결되면 원래 '최근 변경' 문구로 되돌리기
local function clear_error(device)
  if not device:get_field("shown_error") then return end
  device:set_field("shown_error", nil)
  local text = device:get_field("last_change_text")
  if text then emit_text(device, status_cap, "lastChanged", text) end
end

---------------------------------------------------------------------------
-- 컨트롤러 화면 (연결 상태 / 등록 장치 / 이력)
---------------------------------------------------------------------------
local function set_connection(parent, text)
  if parent:get_field("connection_text") == text then return end
  parent:set_field("connection_text", text)
  emit_text(parent, bridge_cap, "connection", text)
end

local function render_history(parent)
  local hist = parent:get_field("history") or {}
  if #hist == 0 then return "아직 기록 없음" end
  local out, len = {}, 0
  for _, line in ipairs(hist) do
    len = len + utf8.len(line) + 1
    if len > LIMITS.recent then break end
    table.insert(out, line)
  end
  return table.concat(out, "\n")
end

local function add_history(parent, line)
  local hist = parent:get_field("history") or {}
  table.insert(hist, 1, line)
  while #hist > HISTORY_MAX do table.remove(hist) end
  parent:set_field("history", hist, { persist = true })
  log.info("[이력] " .. line)
  emit_text(parent, bridge_cap, "lastEvent", line, true)   -- 컨트롤러 '기록' 탭에 누적
  emit_text(parent, bridge_cap, "recent", render_history(parent))
end

local function set_devices(parent, summary, devices)
  if parent:get_field("devices_text") ~= devices then
    parent:set_field("devices_text", devices)
    emit_text(parent, bridge_cap, "devices", devices)
  end
  if parent:get_field("summary_text") ~= summary then
    parent:set_field("summary_text", summary)
    emit_text(parent, bridge_cap, "summary", summary)
  end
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

-- 클래식 API: stat/sta  → { [mac]=true }, 단말 수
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
        log.debug(string.format("[UniFi] %s 마지막 통신 %d초 전 → 미접속 처리", m, newest - ls))
      else
        found[m] = true
        count = count + 1
      end
    end
  end
  return found, nil, string.format("classic API, 접속 %d대%s", count,
    stale > 0 and string.format(" (끊긴 단말 %d대 제외)", stale) or "")
end

-- Integration API(v1, API 키) → { [mac]=true }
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
      if m then found[m] = true; count = count + 1 end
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
  for i, key in ipairs(MAC_SLOTS) do
    local raw = pref(parent, key, "")
    if raw ~= "" then
      if #parse_macs(raw) > 0 then
        create_child(driver, parent, key, "재실 - 사람 " .. i)
      else
        log.warn(string.format("[UniFi] %s 에 올바른 MAC이 없음: %s", key, raw))
      end
    end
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
-- 조회(폴링)
---------------------------------------------------------------------------
-- 사람 장치들의 현재 판정으로 '누군가 재실' 및 컨트롤러 화면 갱신
local function finish_round(driver, parent, results, reason)
  local present_count = 0
  for _, r in ipairs(results) do if r.present then present_count = present_count + 1 end end

  local any = find_child(driver, parent, ANYONE_KEY)
  if any then
    local any_present = present_count > 0
    if #results > 0 and set_presence(any, any_present, reason) then
      add_history(parent, string.format("%s %s → %s", now_text("%m-%d %H:%M"), any.label, LABEL[any_present]))
    end
  end

  local lines = {}
  for _, r in ipairs(results) do table.insert(lines, r.line) end
  if any and #results > 0 then
    table.insert(lines, string.format("%s: %s", any.label, SHORT[present_count > 0]))
  end
  if #lines == 0 then lines = { "등록된 MAC 없음 (설정에서 '사람 N MAC' 입력)" } end
  set_devices(parent, string.format("재실 %d / %d명", present_count, #results), table.concat(lines, "\n"))
end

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
  local away_delay = tonumber(pref(parent, "awayDelay", 300)) or 300

  if not found then
    fail_count[parent.id] = (fail_count[parent.id] or 0) + 1
    first_fail[parent.id] = first_fail[parent.id] or now
    local msg = tostring(err)
    local failing_for = now - first_fail[parent.id]
    log.error(string.format("[UniFi] 조회 실패(%d회 연속, %d초째): %s", fail_count[parent.id], failing_for, msg))
    if fail_count[parent.id] < 2 then return end   -- 한 번의 일시적 오류는 무시

    set_connection(parent, "⚠ 조회 실패: " .. msg .. " (v" .. VERSION .. ")")
    for _, d in ipairs(children_of(driver, parent)) do show_error(d, msg) end

    -- 감지할 수 없는 상태가 '외출 판정 지연' 이상 이어지면 외출 처리
    if pref(parent, "failAway", true) and failing_for >= away_delay then
      local results = {}
      for i, key in ipairs(MAC_SLOTS) do
        local child = find_child(driver, parent, key)
        if child and #parse_macs(pref(parent, key, ""), true) > 0 then
          if set_presence(child, false, "조회 실패 " .. failing_for .. "초") then
            add_history(parent, string.format("%s %s → %s (조회 실패)", now_text("%m-%d %H:%M"), child.label, LABEL[false]))
          end
          table.insert(results, { present = false, line = string.format("%s: %s (조회 실패)", child.label, SHORT[false]) })
        end
      end
      finish_round(driver, parent, results, "조회 실패")
    end
    return
  end

  if (fail_count[parent.id] or 0) > 0 then log.info("[UniFi] 조회 복구") end
  fail_count[parent.id] = 0
  first_fail[parent.id] = nil
  for _, d in ipairs(children_of(driver, parent)) do clear_error(d) end
  set_connection(parent, "✔ 정상 연결 (v" .. VERSION .. ")")
  log.info("[UniFi] 조회 성공: " .. tostring(info))

  local results = {}
  for i, key in ipairs(MAC_SLOTS) do
    local macs = parse_macs(pref(parent, key, ""), true)
    local child = find_child(driver, parent, key)
    if #macs > 0 and child then
      local marks, connected = {}, false
      for _, mac in ipairs(macs) do
        local on = found[mac] == true
        connected = connected or on
        table.insert(marks, mac .. (on and " ✔접속" or " ✘미접속"))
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

      log.info(string.format("[UniFi] %s(%s): %s → %s (%s)", child.label, key,
        table.concat(marks, ", "), LABEL[present], reason))

      if set_presence(child, present, reason) then
        add_history(parent, string.format("%s %s → %s", now_text("%m-%d %H:%M"), child.label, LABEL[present]))
      end

      local short = {}
      for _, mac in ipairs(macs) do
        table.insert(short, short_mac(mac) .. (found[mac] and "✔" or "✘"))
      end
      local extra = (present and not connected) and " (외출 판정 대기)" or ""
      table.insert(results, { present = present,
        line = string.format("%s: %s%s [%s]", child.label, SHORT[present], extra, table.concat(short, " ")) })
    end
  end

  finish_round(driver, parent, results)
end

local function schedule(driver, parent)
  if timers[parent.id] then
    parent.thread:cancel_timer(timers[parent.id])
    timers[parent.id] = nil
  end
  local interval = pref(parent, "pollInterval", 30)
  timers[parent.id] = parent.thread:call_on_schedule(interval, function() poll(driver, parent) end, "unifi-poll")
  parent.thread:call_with_delay(3, function() poll(driver, parent) end)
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
  end
end

local function device_init(driver, device)
  ensure_caps()
  device:online()
  if is_child(device) then
    -- 표준 값과 화면 표시값이 어긋나 있으면 맞춤
    local p = current_presence(device)
    set_presence(device, p == "present", "드라이버 시작 시 보정")
    return
  end
  log.info(string.format("[UniFi] 컨트롤러 시작 (드라이버 v%s, 재실표시=%s, 컨트롤러표시=%s)",
    VERSION, tostring(status_cap ~= nil), tostring(bridge_cap ~= nil)))
  set_connection(device, "조회 대기 중 (v" .. VERSION .. ")")
  emit_text(device, bridge_cap, "recent", render_history(device))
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
      if not (k == "apiKey" or k == "password") then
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
  if timers[device.id] then
    device.thread:cancel_timer(timers[device.id])
    timers[device.id] = nil
  end
  reset_runtime(device)
end

local function refresh_handler(driver, device, command)
  local parent = device
  if is_child(device) then
    parent = driver:get_device_info(device.parent_device_id)
  end
  if parent then
    log.info("[UniFi] 새로고침 요청: " .. tostring(device.label))
    ensure_online(driver, parent)
    poll(driver, parent)
  end
end

---------------------------------------------------------------------------
local unifi_driver = Driver("unifi-wifi-presence", {
  discovery = discovery_handler,
  lifecycle_handlers = {
    added       = device_added,
    init        = device_init,
    infoChanged = info_changed,
    removed     = device_removed,
  },
  capability_handlers = {
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = refresh_handler,
    },
  },
})

log.info(string.format("UniFi WiFi Presence driver v%s started", VERSION))
unifi_driver:run()
