-- UniFi WiFi Presence - SmartThings Edge Driver
-- UniFi 컨트롤러에 접속된 클라이언트(MAC) 목록을 주기적으로 조회해
-- 등록된 휴대폰이 접속되어 있으면 "재실", 일정 시간 끊겨 있으면 "외출"로 표시합니다.

local Driver       = require "st.driver"
local capabilities = require "st.capabilities"
local log          = require "log"
local json         = require "st.json"
local cosock       = require "cosock"
local ltn12        = require "ltn12"

local https = cosock.asyncify "ssl.https"
local http  = cosock.asyncify "socket.http"
pcall(function() http.TIMEOUT = 15; https.TIMEOUT = 15 end)

local MAC_SLOTS   = { "mac1", "mac2", "mac3", "mac4", "mac5", "mac6" }
local ANYONE_KEY  = "anyone"
local PROFILE_CTRL  = "unifi-controller"
local PROFILE_CHILD = "unifi-presence"

-- 장치별 런타임 상태 (메모리)
local timers   = {}   -- [parent.id] = timer
local sessions = {}   -- [parent.id] = { cookie=, csrf= }
local siteIds  = {}   -- [parent.id] = integration API site id
local useClassicWithKey = {} -- [parent.id] = true (integration API 미지원 시)
local polling  = {}   -- [parent.id] = true (중복 조회 방지)
local fail_count = {}      -- [parent.id] = 연속 실패 횟수
local children_online = {} -- [parent.id] = 마지막으로 온라인 처리한 시각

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
local function parse_macs(s)
  local list = {}
  if type(s) ~= "string" then return list end
  for token in s:gmatch("[^,;/%s]+") do
    local m = normalize_mac(token)
    if m then
      table.insert(list, m)
    else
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

local function find_controller(driver)
  for _, d in ipairs(driver:get_devices()) do
    if not is_child(d) then return d end
  end
  return nil
end

local function current_presence(device)
  return device:get_latest_state("main", capabilities.presenceSensor.ID,
    capabilities.presenceSensor.presence.NAME)
end

-- 커스텀 상태("재실 감지됨" / "외출 감지됨") capability (배포 워크플로가 생성)
local status_cap = nil
do
  local ok, ids = pcall(require, "custom_ids")
  if ok and type(ids) == "table" and ids.presence_cap then
    local ok2, cap = pcall(function() return capabilities[ids.presence_cap] end)
    if ok2 and cap then
      status_cap = cap
    else
      log.warn("[UniFi] 커스텀 capability 로드 실패: " .. tostring(ids.presence_cap))
    end
  end
end

local tz_offset_hours = 9   -- 컨트롤러 설정 '시간대'로 갱신됨

local function now_text()
  return os.date("!%Y-%m-%d %H:%M:%S", os.time() + tz_offset_hours * 3600)
end

local function current_status(device)
  if not status_cap then return nil end
  return device:get_latest_state("main", status_cap.ID, "presence")
end

local function set_presence(device, present)
  local std   = present and "present" or "not present"
  local label = present and "재실 감지됨" or "외출 감지됨"
  local custom_missing = status_cap ~= nil and current_status(device) == nil

  if current_presence(device) == std and not custom_missing then return end

  local when = now_text()
  -- 드라이버 로그 기록 (smartthings edge:drivers:logcat 으로 확인)
  log.info(string.format("[재실 기록] %s : %s (%s)", device.label, label, when))

  -- 표준 재실 센서 (다른 연동/호환용)
  device:emit_event(present and capabilities.presenceSensor.presence.present()
                             or capabilities.presenceSensor.presence.not_present())

  -- 앱 표시 + 기록(History) : "재실 감지됨" / "외출 감지됨"
  local text = label .. " · " .. when
  device:set_field("last_change_text", text, { persist = true })
  device:set_field("shown_error", nil)
  if status_cap then
    pcall(function()
      device:emit_event(status_cap.presence(present and "present" or "away"))
      device:emit_event(status_cap.lastChanged(text))
    end)
  end
end

-- UTF-8 문자 단위로 자르기 (lastChanged 최대 100자)
local function utf8_cut(s, n)
  local ok, pos = pcall(utf8.offset, s, n + 1)
  if ok and pos then return s:sub(1, pos - 1) end
  return s
end

-- 조회 실패 원인을 재실 장치 상세 화면('최근 변경')에 표시
local function show_error(device, msg)
  if not status_cap then return end
  if device:get_field("shown_error") == msg then return end
  device:set_field("shown_error", msg)
  pcall(function()
    device:emit_event(status_cap.lastChanged(utf8_cut("⚠ 조회 실패: " .. msg, 100)))
  end)
end

-- 오류가 해결되면 원래 '최근 변경' 문구로 되돌리기
local function clear_error(device)
  if not device:get_field("shown_error") then return end
  device:set_field("shown_error", nil)
  local text = device:get_field("last_change_text")
  if status_cap and text then
    pcall(function() device:emit_event(status_cap.lastChanged(text)) end)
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
  if not ok then return nil, "request error: " .. tostring(r1) end
  if r1 == nil then return nil, "connection failed: " .. tostring(code) end
  return tonumber(code), table.concat(chunks), resp_headers or {}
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
  log.info("[UniFi] login success")
  return true
end

-- 클래식 API: stat/sta  → { [mac]=true }
local function fetch_classic(device, headers)
  local site = pref(device, "site", "default")
  local path = (pref(device, "ctrlType", "unifios") == "unifios")
    and ("/proxy/network/api/s/" .. site .. "/stat/sta")
    or  ("/api/s/" .. site .. "/stat/sta")
  local code, body = request("GET", base_url(device) .. path, headers)
  if code ~= 200 then return nil, code or body end
  local obj = decode(body)
  if not obj or type(obj.data) ~= "table" then return nil, "bad json" end
  local found = {}
  for _, c in ipairs(obj.data) do
    local m = normalize_mac(c.mac)
    if m then found[m] = true end
  end
  return found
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
  end

  local found, offset, limit = {}, 0, 200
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
      if m then found[m] = true end
    end
    local total = tonumber(obj.totalCount) or 0
    offset = offset + #obj.data
    if #obj.data == 0 or offset >= total then break end
  end
  return found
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

-- 접속 중인 MAC 목록 가져오기
local function fetch_clients(device)
  local auth = pref(device, "authType", "apikey")

  if auth == "apikey" then
    if pref(device, "apiKey", "") == "" then return nil, "API 키가 비어 있습니다 (컨트롤러 설정)" end
    local ierr
    if not useClassicWithKey[device.id] then
      local found, err = fetch_integration(device)
      if found then return found end
      ierr = err
      if err == 401 or err == 403 then return nil, "API 키 " .. describe(err) end
      log.warn("[UniFi] integration API 실패(" .. tostring(err) .. "), 클래식 API로 재시도")
    end
    local found, err = fetch_classic(device, { ["X-API-KEY"] = pref(device, "apiKey", "") })
    if found then useClassicWithKey[device.id] = true; return found end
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
    local found, err = fetch_classic(device, hdr)
    if found then return found end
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
  log.info("[UniFi] create child: " .. key)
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

---------------------------------------------------------------------------
-- 조회(폴링)
---------------------------------------------------------------------------
local function children_of(driver, parent)
  local list = {}
  for _, d in ipairs(driver:get_devices()) do
    if d.parent_device_id == parent.id then table.insert(list, d) end
  end
  return list
end

-- 부모/자식 장치 온라인 처리 (10분마다 한 번씩 다시 보내 앱 상태와 맞춤)
local ONLINE_REFRESH = 600
local function ensure_online(driver, parent, force)
  local now = os.time()
  if not force and children_online[parent.id] and (now - children_online[parent.id]) < ONLINE_REFRESH then
    return
  end
  parent:online()
  for _, d in ipairs(children_of(driver, parent)) do d:online() end
  children_online[parent.id] = now
end

local function poll(driver, parent)
  if polling[parent.id] then return end
  polling[parent.id] = true
  tz_offset_hours = tonumber(pref(parent, "tzOffset", 9)) or 9

  local ok, found, err = pcall(fetch_clients, parent)
  polling[parent.id] = nil
  if not ok then found, err = nil, found end

  -- 장치는 항상 온라인으로 유지한다.
  -- (부모를 오프라인으로 만들면 플랫폼이 자식 재실 장치까지 오프라인으로 바꾸고,
  --  조회가 계속 실패하면 영영 복구되지 않음 → 실패 원인은 화면 문구로 대신 표시)
  ensure_online(driver, parent)

  if not found then
    -- 실패 시 재실 상태를 바꾸지 않음 (오탐 '외출' 방지)
    fail_count[parent.id] = (fail_count[parent.id] or 0) + 1
    local msg = tostring(err)
    log.error(string.format("[UniFi] 조회 실패(%d회 연속): %s", fail_count[parent.id], msg))
    -- 일시적인 오류는 무시하고, 연속 2회부터 재실 장치 상세 화면에 원인 표시
    if fail_count[parent.id] >= 2 then
      for _, d in ipairs(children_of(driver, parent)) do show_error(d, msg) end
    end
    return
  end
  if (fail_count[parent.id] or 0) > 0 then
    log.info("[UniFi] 조회 복구")
  end
  fail_count[parent.id] = 0
  for _, d in ipairs(children_of(driver, parent)) do clear_error(d) end

  local now = os.time()
  local away_delay = pref(parent, "awayDelay", 300)
  local anyone_present = false
  local configured = 0

  for _, key in ipairs(MAC_SLOTS) do
    local macs = parse_macs(pref(parent, key, ""))
    local child = find_child(driver, parent, key)
    if #macs > 0 and child then
      configured = configured + 1
      -- 등록된 단말 중 하나라도 접속되어 있으면 재실
      local connected = false
      for _, mac in ipairs(macs) do
        if found[mac] then connected = true; break end
      end
      if connected then
        child:set_field("last_seen", now, { persist = true })
        set_presence(child, true)
        anyone_present = true
      else
        local last = child:get_field("last_seen") or 0
        if current_presence(child) == "present" and (now - last) < away_delay then
          anyone_present = true   -- 지연 시간 동안은 재실 유지
          log.debug(string.format("[UniFi] %s 미접속 %ds (외출 판정까지 %ds)",
            child.label, now - last, away_delay - (now - last)))
        else
          set_presence(child, false)
        end
      end
    end
  end

  local any = find_child(driver, parent, ANYONE_KEY)
  if any and configured > 0 then set_presence(any, anyone_present) end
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
  children_online[parent.id] = nil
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
    ensure_online(driver, ctrl, true)
    ctrl.thread:call_with_delay(5, function()
      ensure_online(driver, ctrl, true)   -- 방금 다시 만든 장치까지 포함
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
  if is_child(device) then
    if current_presence(device) == nil then
      set_presence(device, false)   -- 초기 상태: 외출 감지됨 (첫 조회에서 바로 갱신)
    end
  end
end

local function device_init(driver, device)
  if is_child(device) then
    device:online()
    return
  end
  ensure_online(driver, device, true)
  sync_children(driver, device)
  schedule(driver, device)
end

local function info_changed(driver, device, event, args)
  if is_child(device) then return end
  local old = (args and args.old_st_store and args.old_st_store.preferences) or {}
  local changed = false
  for k, v in pairs(device.preferences or {}) do
    if old[k] ~= v then changed = true; break end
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
    ensure_online(driver, parent, true)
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

log.info("UniFi WiFi Presence driver started")
unifi_driver:run()
