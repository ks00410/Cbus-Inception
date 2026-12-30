-- =============================================================================
-- inception.lua
-- VERSION: 1.2.0 (2026-12-30)
-- Integrates the Inner Range Inception alarm system with C-Bus.
--
-- CHANGELOG:
--   v1.2.0 (2026-12-30): FIX: a poll loop that never waited. The live review monitor kept answering at once with the same event, so
--                        the resident ran back to back (about 24% of the controller's CPU, and last_alarm_event rewritten every second).
--                        (1) The newest review event is chosen by its tick time, not by its position in the reply, and the reference
--                        tokens only move forward. (2) A review reply with nothing newer than the last one is "stale": it writes
--                        nothing, is logged once, and the review subscription is paused for REVIEW_MUTE_SECS so the poll can block
--                        again. (3) A reply that comes back in under MIN_CYCLE_SECS is padded to that length, so no server behaviour
--                        can turn the poll into a busy loop. (4) Area, door, input, output and review text are written only when
--                        they change (refreshed every 10 minutes). Control functions still always write their result.
--   v1.1.2 (2026-12-22): FIX: "GET error 404 on api/v1/system-info". API_ROOT already ends in /api/v1, so the startup call asked for
--                        .../api/v1/api/v1/system-info. It is now "system-info", like the other endpoints. Cosmetic: the system name and serial
--                        were never logged, but monitoring was not affected.
--   v1.1.1 (2026-12-22): FIX: the file now ends with "return A". Without it require() returns true, and a resident script that does
--                        local inception = require("user.inception") failed with "attempt to index local 'inception' (a boolean value)".
--                        The global "inception" is still set, so the older require-then-global style keeps working.
--   v1.1.0 (2026-12-21): (1) Control_Area accepts a user PIN (opts.pin): Inception checks it and runs the activity as that user
--                        (ExecuteAsOtherUser / OtherUserPIN in the REST API), so no code needs to be stored on the controller.
--                        (2) A request that carries a PIN is never written to the log, even in debug mode.
--                        (3) A rejected control request (bad PIN, no permission) no longer starts the offline backoff, so a wrong
--                        PIN cannot stop state monitoring. Only network errors and 5xx responses back off.
--                        (4) Pending arm / disarm activities expire after PENDING_ACTIVITY_TTL seconds, so a lost progress
--                        message cannot leave a subscription in every poll.
--                        (5) Debug logging accepts 1 as well as true.
--                        (6) Control_Area reads back the result: it returns ok, message and activity id as a second value.
--   v1.0.0 (2026-11-06): First documented release.
--
-- FEATURES:
--   - Long-poll state monitoring for areas, doors, inputs/zones and outputs
--   - Area arm/disarm control with activity progress feedback
--   - Door control (lock, unlock, open, timed unlock, lockout, etc.)
--   - Output control (on, off, toggle, pulse)
--   - Dynamic entity discovery at startup — no GUIDs in secrets required
--   - Live review event monitoring (security and access events)
--   - Exponential backoff when the Inception system is unreachable
--
-- RESIDENT SCRIPT USAGE:
--   require("user.Inception")
--   inception.Resident_Poll()
--
-- CONTROL USAGE (from any C-Bus event script):
--   require("user.Inception")
--   inception.Control_Area(inception.GetEntityId("area", "House"), "Arm")
--   inception.Control_Door(inception.GetEntityId("door", "Garage Office Door"), "Open")
--   inception.Control_Output(inception.GetEntityId("output", "CCTV"), "On")
--
-- =============================================================================
-- REQUIRED C-BUS USER PARAMETERS
-- The following params must exist in the C-Bus project before running.
-- All params are String type unless noted. Network: as set in CBUS_NETWORK.
--
-- Fixed params (always required):
--   Debug Logging      Boolean — set to 1 to enable verbose logging
--   last_alarm_event   Receives the most recent security/access event description
--   alarmstate_detail  Receives the result of the last arm/disarm activity
--
-- Dynamic params (defined by MONITOR_CONFIG below):
--   One String param per entry in MONITOR_CONFIG, named by the "param" field.
--   Example — with the default MONITOR_CONFIG the required params are:
--     alarmstate       Area arm state       e.g. "Armed - Away Arm"
--     garagedoor       Garage door state    e.g. "Locked - Closed"
--     security_zone1   Zone 1 input state   e.g. "Sealed"
--     security_zone2   Zone 2 input state   e.g. "Active"
--     cctv_output      CCTV output state    e.g. "Off"
--
--   To monitor additional entities, add entries to MONITOR_CONFIG and create
--   matching user params in C-Bus with the same names.
-- =============================================================================

local secrets = require("user.secrets")

-- inception is the public module table, registered as a global so C-Bus can
-- call inception.Resident_Poll() and control functions from any script.
local A = {}
inception = A

-- =============================================================================
-- CONSTANTS & DEFAULTS
-- =============================================================================

-- Inception REST API base URL and API token helper
local function getSecrets()
  if type(secrets) == "table" then
    if secrets.inception and type(secrets.inception) == "table" then
      return secrets.inception.API_ROOT or secrets.API_ROOT,
             secrets.inception.api_token or secrets.api_token
    end
    return secrets.API_ROOT, secrets.api_token
  end
  return nil, nil
end

-- HTTP timeout in seconds for standard (non-long-poll) GET requests.
local HTTP_TIMEOUT = 10

-- HTTP timeout in seconds for the long-poll monitor-updates POST request.
-- The Inception server holds the connection for up to 60 s waiting for events;
-- allow a small buffer to avoid premature client-side timeouts.
local HTTP_TIMEOUT_LONGPOLL = 61

-- Default C-Bus network name that owns all Inception user parameters.
local DEFAULT_CBUS_NETWORK = "Ethernet"

-- Default C-Bus user param that receives the most recent security/access review event.
local DEFAULT_REVIEW_EVENT_PARAM = "last_alarm_event"

-- Default C-Bus user param that receives the result of the last area arm/disarm activity.
local DEFAULT_ALARM_DETAIL_PARAM = "alarmstate_detail"

-- Review event categories to subscribe to via LiveReviewEvents.
-- Accepted values: "System", "Audit", "Access", "Security", "Hardware"
local REVIEW_CATEGORIES = "Security,Access"

-- Seconds after which an arm / disarm activity that has received no final result is dropped from the poll subscriptions.
local PENDING_ACTIVITY_TTL = 300

-- A poll that returns in less than this many seconds is padded to this length. The long-poll normally blocks for up to 60 s,
-- so a faster reply only happens when something is repeating.
local MIN_CYCLE_SECS = 1

-- How long the review subscription is left out of the poll after it returns nothing newer than the last event it sent.
local REVIEW_MUTE_SECS = 30

-- A value written with the change-only helper is written again after this many seconds even if unchanged, so a value that was
-- cleared or overwritten by something else comes back.
local REWRITE_AFTER_SECS = 600

-- Backoff delays (seconds) applied after consecutive failed requests.
-- Indexed by failure count; the last entry is reused for all further failures.
-- 1st failure → 30 s, 2nd → 60 s, 3rd → 120 s, 4th+ → 300 s (5 min).
local BACKOFF_DELAYS = { 30, 60, 120, 300 }

-- Default monitored entities if not provided in resident script config table.
local DEFAULT_MONITOR_CONFIG = {
  areas = {
    { name = "House",              param = "alarmstate"     },
  },
  doors = {
    { name = "Garage Office Door", param = "garagedoor"    },
  },
  inputs = {
    { name = "Hallway",            param = "security_zone1" },
    { name = "Lounge",             param = "security_zone2" },
  },
  outputs = {
    { name = "CCTV",               param = "cctv_output"   },
  },
}

-- =============================================================================
-- LOOKUP TABLES
-- Static data tables used throughout the script.
-- =============================================================================

-- Bitmask label arrays for each entity type.
-- Bit position 0 (value 1) maps to index 1, bit 1 (value 2) to index 2, etc.
-- Values match the Inception REST API *PublicStates enumerations.

local AREA_FLAGS = {
  "Armed", "Alarm", "Entry Delay", "Exit Delay", "Arm Warning",
  "Defer Disarmed", "Detecting Active Inputs", "Walk Test Active",
  "Away Arm", "Stay Arm", "Sleep Arm", "Disarmed", "Arm Ready",
}

local DOOR_FLAGS = {
  "Unlocked", "Open", "Locked Out", "Forced", "Held Open Warning",
  "Held Open Too Long", "Breakglass", "Reader Tamper", "Locked", "Closed",
  "Held Response Muted", "Battery Low", "Lock Offline",
}

local INPUT_FLAGS = {
  "Active", "Tamper", "Isolated", "Mask", "Low Battery", "Poll Failed",
  "Sealed", "Wireless Door Battery Low", "Wireless Door Lock Offline",
}

local OUTPUT_FLAGS = {
  "On", "Off",
}

-- Maps entity type strings to their bitmask flag arrays.
local FLAGS = {
  area   = AREA_FLAGS,
  door   = DOOR_FLAGS,
  input  = INPUT_FLAGS,
  output = OUTPUT_FLAGS,
}

-- Defines the long-poll subscription for each entity state type.
-- Used to build the monitor-updates payload and map response IDs to types.
local SUBSCRIPTIONS = {
  area   = { id = "CBUS-Areas-Monitor",  stateType = "AreaState"   },
  door   = { id = "CBUS-Doors-Monitor",  stateType = "DoorState"   },
  input  = { id = "CBUS-Input-Monitor",  stateType = "InputState"  },
  output = { id = "CBUS-Output-Monitor", stateType = "OutputState" },
}

-- Maps summary response top-level JSON keys to entity types.
local SUMMARY_KEYS = {
  area   = "Areas",
  door   = "Doors",
  input  = "Inputs",
  output = "Outputs",
}

-- Maps entity types to their summary GET endpoints.
local SUMMARY_ENDPOINTS = {
  area   = "control/area/summary",
  door   = "control/door/summary",
  input  = "control/input/summary",
  output = "control/output/summary",
}

-- Ordered list of entity types — controls discovery and subscription order.
local ENTITY_TYPES = { "area", "door", "input", "output" }

-- =============================================================================
-- MODULE STATE
-- Variables that persist between poll cycles.
-- =============================================================================

-- _entityMap is built dynamically by _discoverEntities() on the first poll.
-- Each entry: { id (GUID), param (C-Bus user param name), type (entity type) }
-- Nil until discovery has completed; set to {} if discovery finds nothing.
local _entityMap = nil

-- _entityIds maps { type → { name → GUID } } for all discovered entities.
-- Used by GetEntityId() so external scripts can look up GUIDs by friendly name.
local _entityIds = {}

-- timeSinceUpdate tokens returned by the Inception API with each response.
-- Sent back on the next request so the server only returns events newer than
-- the last received update. "0" triggers a full state snapshot on first poll.
local _tsu = {}
for _, t in ipairs(ENTITY_TYPES) do
  _tsu[SUBSCRIPTIONS[t].id] = "0"
end

-- LiveReviewEvents reference fields — updated after each received review event
-- so the next request only returns events newer than the last received one.
local _reviewReferenceId   = ""
local _reviewReferenceTime = ""

-- Review subscription is left out of the poll until this os.time() (see REVIEW_MUTE_SECS), and when the stale reply was last logged.
local _reviewMuteUntil = 0
local _staleLoggedAt   = 0

-- Fast-reply diagnostic: how many polls in a row came back in under MIN_CYCLE_SECS, which subscription answered last, and when the
-- warning was last logged.
local _fastCount, _lastReplyId, _fastLoggedAt = 0, "none", 0

-- Last value written by the change-only helper, per param, and when.
local _lastWritten   = {}
local _lastWrittenAt = {}

-- Tracks pending activity IDs awaiting progress results.
-- Maps activityId → { label } so progress responses can be labelled in the log.
local _pendingActivities = {}

-- Consecutive API failure count and the earliest os.time() at which the next
-- request is permitted. Both reset to 0 on any successful response.
local _failCount  = 0
local _retryAfter = 0

-- Tracks which "missing param" warnings have already been logged so the
-- C-Bus log is not flooded with the same message on every poll cycle.
local _missingParamWarned = {}

-- =============================================================================
-- LOGGING HELPERS
-- =============================================================================

-- Returns true if explicit_debug is true or if the C-Bus user param evaluates directly to boolean true.
local function isDebuggingEnabled(network, debug_param, explicit_debug)
  if explicit_debug == true then return true end
  if debug_param and type(debug_param) == "string" and #debug_param > 0 then
    local net = network or DEFAULT_CBUS_NETWORK
    local ok, val = pcall(GetUserParam, net, debug_param)
    return ok and (val == true or val == 1 or val == "1")
  end
  return false
end

-- Writes str to the C-Bus log only when debugEnabled is true.
-- Always pass the cached dbg flag — never call isDebuggingEnabled() per-write.
local function debuglog(str, debugEnabled)
  if debugEnabled then log("INCEPTION [DEBUG]: " .. tostring(str)) end
end

-- =============================================================================
-- C-BUS I/O HELPERS
-- =============================================================================
-- GetUserParam and SetUserParam raise hard Lua errors for params that do not
-- exist in the C-Bus project. Both helpers use pcall to handle this safely.

-- Reads a user param. Returns the value on success, or nil on error.
local function safeGetUserParam(network, name)
  local ok, val = pcall(GetUserParam, network, name)
  return ok and val or nil
end

-- Writes a value to a user param.
-- Silently does nothing if value is nil or empty.
-- Logs a warning once per missing param per session (suppressed on repeats
-- unless debug logging is enabled).
local function safeSetUserParam(network, name, value, debugEnabled)
  if value == nil or value == "" then return end
  local ok = pcall(SetUserParam, network, name, value)
  if not ok then
    local key = tostring(network) .. ":" .. tostring(name)
    if debugEnabled or not _missingParamWarned[key] then
      log("INCEPTION: UserParam '" .. tostring(name) .. "' does not exist on network '"
          .. tostring(network) .. "' – skipping write")
      _missingParamWarned[key] = true
    end
  end
end

-- Resolve C-Bus UserParam name (checks config.cbus_params overrides first, then falls back to prefix or default)
local function getParamName(config, name)
  local params = config and config.cbus_params
  if params and params[name] then
    return params[name]
  end
  local pfx = (config and config.param_prefix) or ""
  return pfx .. name
end

-- Like safeSetUserParam, but skips the write when the value is the same as the last one written here (and was written less than
-- REWRITE_AFTER_SECS ago). Every SetUserParam is a bus write that is pushed to dashboards, so repeating an unchanged value costs CPU.
-- Returns true when a write was made.
local function setIfChanged(network, name, value, debugEnabled)
  if value == nil or value == "" then return false end
  local key = tostring(network) .. ":" .. tostring(name)
  local now = os.time()
  if _lastWritten[key] == value and now - (_lastWrittenAt[key] or 0) < REWRITE_AFTER_SECS then
    return false
  end
  _lastWritten[key], _lastWrittenAt[key] = value, now
  safeSetUserParam(network, name, value, debugEnabled)
  return true
end

-- =============================================================================
-- UTILITY FUNCTIONS
-- =============================================================================

-- Returns true when s is nil or an empty string.
local function isempty(s)
  return s == nil or s == ""
end

-- Decodes an Inception PublicState bitmask integer into a human-readable
-- dash-separated string using the provided flag label array.
-- Example: decodeBitmask(3, AREA_FLAGS) → "Armed - Alarm"
-- Returns an empty string if no flags are set.
local function decodeBitmask(value, flags)
  local parts = {}
  for i = 0, #flags - 1 do
    if bit.band(value, 2^i) > 0 then
      parts[#parts + 1] = flags[i + 1]
    end
  end
  return table.concat(parts, " - ")
end

-- =============================================================================
-- BACKOFF HELPERS
-- =============================================================================

-- Called after every failed request. Increments the failure counter and
-- sets _retryAfter to prevent further requests until the backoff window expires.
local function _recordFailure()
  _failCount = _failCount + 1
  local delay = BACKOFF_DELAYS[math.min(_failCount, #BACKOFF_DELAYS)]
  _retryAfter = os.time() + delay
  log("INCEPTION: offline or no response (failure #" .. _failCount
      .. ") – backing off for " .. delay .. " s.")
end

-- Called after every successful response. Resets backoff state and logs a
-- recovery message if requests had previously been failing.
local function _recordSuccess()
  if _failCount > 0 then
    log("INCEPTION: connection restored after " .. _failCount .. " failure(s).")
  end
  _failCount  = 0
  _retryAfter = 0
end

-- =============================================================================
-- HTTP FUNCTIONS
-- =============================================================================

-- Sends a GET request to the Inception REST API.
-- Returns the decoded JSON table on success, or nil on HTTP error or bad JSON.
local function Inception_Get(endpoint, api_root_override, token_override)
  local http = require("socket.http")
  local json = require("json")
  http.TIMEOUT = HTTP_TIMEOUT

  local api_root, api_token = getSecrets()
  api_root = api_root_override or api_root
  api_token = token_override or api_token

  if not api_root or not api_token then
    log("INCEPTION: Missing API_ROOT or api_token in secrets or configuration.")
    return nil
  end

  local body, code, _, status = http.request {
    method  = "GET",
    url     = api_root .. "/" .. endpoint,
    headers = {
      ["Accept"]        = "application/json",
      ["Authorization"] = "APIToken " .. api_token,
    },
  }

  if code ~= 200 then
    log("INCEPTION: GET error " .. tostring(code)
        .. " on " .. endpoint .. " – " .. tostring(body))
    return nil
  elseif isempty(body) then
    log("INCEPTION: GET empty response on " .. endpoint)
    return nil
  end

  local decoded = json.pdecode(body)
  if not decoded then
    log("INCEPTION: GET failed to decode JSON from " .. endpoint)
    return nil
  end

  return decoded
end

-- Sends a POST request to the Inception REST API.
-- Returns the raw response body string on success.
-- Returns nil on HTTP error (triggers backoff) or empty body (normal long-poll
-- timeout — not treated as a failure).
function A.Inception_Post(payload, endpoint, dbg, api_root_override, token_override, private)
  local http = require("socket.http")
  http.TIMEOUT = HTTP_TIMEOUT_LONGPOLL

  local api_root, api_token = getSecrets()
  api_root = api_root_override or api_root
  api_token = token_override or api_token

  if not api_root or not api_token then
    log("INCEPTION: Missing API_ROOT or api_token in secrets or configuration.")
    return nil
  end

  local body, code, _, status = http.request {
    method  = "POST",
    url     = api_root .. "/" .. endpoint,
    headers = {
      ["Accept"]        = "application/json",
      ["Authorization"] = "APIToken " .. api_token,
    },
    body = payload,
  }

  -- A request flagged private carries a PIN: never write it, or its response, to the log.
  if private then
    debuglog("INCEPTION POST /" .. endpoint .. " (private request, body not logged) code: " .. tostring(code), dbg)
  else
    debuglog("INCEPTION POST /" .. endpoint
      .. "\n  code:   " .. tostring(code)
      .. "\n  status: " .. tostring(status)
      .. "\n  body:   " .. tostring(body), dbg)
  end

  if code ~= 200 then
    log("INCEPTION: POST error " .. tostring(code)
        .. " on " .. endpoint .. (private and "" or (" – " .. tostring(body))))
    -- A 4xx on a control request means Inception answered and refused it (bad PIN, no permission): it is online, so do not back off.
    -- Network failures (code is a string or nil) and 5xx responses still back off.
    local refused = type(code) == "number" and code >= 400 and code < 500 and endpoint ~= "monitor-updates"
    if not refused then
      _recordFailure()
    end
    return nil
  elseif isempty(body) then
    -- An empty body on monitor-updates means no events arrived in 60 s — normal.
    _recordSuccess()
    return nil
  else
    _recordSuccess()
    return body
  end
end

-- =============================================================================
-- ENTITY DISCOVERY
-- Called once on the first Resident_Poll cycle. Fetches summary data from the
-- Inception API to:
--   1. Log the system name and serial number.
--   2. Log all entity names visible to the API user (useful for configuring
--      MONITOR_CONFIG and diagnosing permission issues).
--   3. Match discovered entities by name against MONITOR_CONFIG and build
--      _entityMap with the resolved GUIDs.
--   4. Write each matched entity's current state to C-Bus immediately, so
--      params are populated before the first long-poll response arrives.
-- =============================================================================

local function _discoverEntities(cfg_obj, cbus_net, dbg)
  local monitor_tbl = cfg_obj and (cfg_obj.monitor or cfg_obj.MONITOR_CONFIG) or DEFAULT_MONITOR_CONFIG
  local api_root_override = cfg_obj and cfg_obj.api_url
  local token_override    = cfg_obj and cfg_obj.api_token

  -- ── System info ─────────────────────────────────────────────────────────────
  -- Log the system name and serial number so it is easy to confirm which
  -- Inception controller the script is connected to.
  local sysinfo = Inception_Get("system-info", api_root_override, token_override)
  if sysinfo then
    log("INCEPTION: connected to '" .. tostring(sysinfo["SystemName"])
        .. "' [S/N: " .. tostring(sysinfo["SerialNumber"]) .. "]")
  end

  log("INCEPTION: starting entity discovery...")

  local entityMap = {}

  for _, entityType in ipairs(ENTITY_TYPES) do
    local summary = Inception_Get(SUMMARY_ENDPOINTS[entityType], api_root_override, token_override)
    if not summary then
      log("INCEPTION: could not fetch " .. entityType .. " summary – skipping.")
    else
      local entities = summary[SUMMARY_KEYS[entityType]]
      if type(entities) ~= "table" then
        log("INCEPTION: unexpected response format for " .. entityType
            .. " summary – skipping.")
      else

      -- ── Log all available entities of this type ─────────────────────────────
      -- Helps operators identify names for MONITOR_CONFIG and diagnose cases
      -- where the API user lacks permission to see certain items.
      local available = {}
      for _, entry in pairs(entities) do
        available[#available + 1] = entry["EntityInfo"]["Name"]
      end
      table.sort(available)
      if #available > 0 then
        log("INCEPTION: available " .. entityType .. "s – "
            .. table.concat(available, ", "))
      else
        log("INCEPTION: no " .. entityType .. "s visible to this API user.")
      end

      -- ── Build _entityIds lookup for this type ───────────────────────────────
      -- Populated for all discovered entities (not just monitored ones) so that
      -- GetEntityId() can resolve any entity for control scripts.
      _entityIds[entityType] = _entityIds[entityType] or {}
      for _, entry in pairs(entities) do
        _entityIds[entityType][entry["EntityInfo"]["Name"]] = entry["EntityInfo"]["ID"]
      end

      -- ── Match MONITOR_CONFIG entries against discovered entities ────────────
      local configEntries = monitor_tbl[entityType .. "s"] or {}
      for _, cfg in ipairs(configEntries) do
        local id = _entityIds[entityType][cfg.name]
        if not id then
          log("INCEPTION: WARNING – " .. entityType .. " '" .. cfg.name
              .. "' not found in Inception."
              .. " Check the name in MONITOR_CONFIG matches exactly.")
        else
          -- Retrieve CurrentState from the summary for the initial C-Bus write.
          local state = 0
          for _, entry in pairs(entities) do
            if entry["EntityInfo"]["Name"] == cfg.name then
              state = entry["CurrentState"] or 0
              break
            end
          end

          local param_name = getParamName(cfg_obj, cfg.param or cfg.name)

          -- Register this entity for long-poll state processing.
          entityMap[#entityMap + 1] = {
            id    = id,
            param = param_name,
            type  = entityType,
          }

          -- Write the current state to C-Bus immediately so params are
          -- populated before the first long-poll response arrives.
          local decoded = decodeBitmask(state, FLAGS[entityType])
          setIfChanged(cbus_net, param_name, decoded, dbg)

          debuglog("INCEPTION: mapped " .. entityType .. " '" .. cfg.name
                   .. "' → " .. param_name
                   .. " (ID: " .. id .. ")"
                   .. " initial state: " .. decoded, dbg)
        end
      end
      end -- type check
    end
  end

  log("INCEPTION: discovery complete – monitoring "
      .. #entityMap .. " entity/entities.")
  return entityMap
end

-- =============================================================================
-- RESPONSE HANDLERS
-- Private functions that process each type of long-poll response.
-- =============================================================================

-- Handles a MonitorEntityStates response — decodes updated entity states and
-- writes them to their corresponding C-Bus user params.
local function _handleEntityStates(result, cbus_net, dbg)
  local responseId = tostring(result["ID"])
  local resultData = result["Result"]

  if not resultData then
    log("INCEPTION: MonitorEntityStates response missing 'Result' field.")
    return
  end

  -- Advance the timeSinceUpdate token so the next request fetches only newer events.
  if _tsu[responseId] ~= nil then
    _tsu[responseId] = tostring(resultData["updateTime"])
  end

  local stateData = resultData["stateData"]
  if not stateData then return end

  for i = 1, #stateData do
    local entityId   = stateData[i]["ID"]
    local publicState = stateData[i]["PublicState"]
    if publicState == nil then
      debuglog("INCEPTION: entity " .. tostring(entityId)
               .. " has no PublicState – skipping.", dbg)
    else
      for _, entry in ipairs(_entityMap) do
        if entry.id == entityId then
          local flagSet = FLAGS[entry.type]
          if flagSet then
            local status = decodeBitmask(publicState, flagSet)
            setIfChanged(cbus_net, entry.param, status, dbg)
            debuglog("INCEPTION: " .. entry.param .. " = " .. status, dbg)
          end
          break
        end
      end
    end
  end
end

-- Tick counts (18 digits) are larger than a Lua number can hold exactly, so they are kept and compared as text.
local function tickText(v)
  if v == nil then return "" end
  if type(v) == "number" then return string.format("%.0f", v) end
  return tostring(v)
end

-- True when tick text a is later than tick text b. Both are plain digit strings; the longer one is the larger number.
local function tickAfter(a, b)
  if b == "" then return a ~= "" end
  if a == "" then return false end
  if #a ~= #b then return #a > #b end
  return a > b
end

-- Handles a LiveReviewEvents response — writes the most recent event description
-- to REVIEW_EVENT_PARAM and advances the reference tokens for the next request.
--
-- The newest event is found by its tick time, not by its position in the reply, and the reference only ever moves forward.
-- A reply that holds nothing newer than the reference is "stale" (the server answered at once with an event we already have).
-- It writes nothing, and the review subscription is left out of the poll for REVIEW_MUTE_SECS so the long-poll can block again.
local function _handleReviewEvents(result, review_param, cbus_net, dbg)
  local events = result["Result"]
  if type(events) ~= "table" or #events == 0 then return end

  local latest, latestTick = nil, ""
  for i = 1, #events do
    local e = events[i]
    local tick = tickText(e["ReferenceTime"] ~= nil and e["ReferenceTime"] or e["WhenTicks"])
    if latest == nil or not tickAfter(latestTick, tick) then
      latest, latestTick = e, tick
    end
  end

  if _reviewReferenceTime ~= "" and not tickAfter(latestTick, _reviewReferenceTime) then
    _reviewMuteUntil = os.time() + REVIEW_MUTE_SECS
    if os.time() - _staleLoggedAt > REWRITE_AFTER_SECS then
      _staleLoggedAt = os.time()
      log("INCEPTION: review monitor returned only events it had already sent – pausing it for "
          .. REVIEW_MUTE_SECS .. " s. (Logged once per " .. REWRITE_AFTER_SECS .. " s.)")
    end
    debuglog("INCEPTION: stale review reply (" .. #events .. " event(s), newest tick " .. latestTick
             .. ", reference " .. _reviewReferenceTime .. ")", dbg)
    return
  end

  -- Advance the reference tokens so the next request only returns newer events.
  _reviewReferenceId   = latest["Id"] ~= nil and tostring(latest["Id"]) or ""
  _reviewReferenceTime = latestTick

  -- Build a readable label from description, who, and timestamp.
  local description = tostring(latest["Description"] or "")
  local when        = tostring(latest["When"]         or "")
  local who         = tostring(latest["Who"]          or "")

  local label = description
  if who ~= "" and who ~= "nil" then
    label = label .. " (" .. who .. ")"
  end
  if when ~= "" and when ~= "nil" then
    label = label .. " @ " .. when
  end

  setIfChanged(cbus_net, review_param, label, dbg)
  debuglog("INCEPTION: review event – " .. label, dbg)

  -- When debug is on, log every received event for full visibility.
  if dbg then
    for i = 1, #events do
      local e = events[i]
      log("INCEPTION: event – " .. tostring(e["Description"])
          .. " | " .. tostring(e["When"])
          .. " | who: " .. tostring(e["Who"]))
    end
  end
end

-- Handles an ActivityProgress response — logs the arm/disarm result and writes
-- it to ALARM_DETAIL_PARAM. Removes the activity from _pendingActivities once
-- it reaches a terminal state (Success or Failure).
local function _handleActivityProgress(result, detail_param, cbus_net, dbg)
  local resultData = result["Result"]
  if not resultData then return end

  local actId   = resultData["ActivityId"] and tostring(resultData["ActivityId"]) or ""
  local pending = _pendingActivities[actId]
  local msgs    = resultData["Messages"]
  if not msgs or #msgs == 0 then return end

  -- Warn if we receive progress for an activity we are not tracking.
  -- This can happen if the script restarted mid-activity.
  if actId == "" then
    debuglog("INCEPTION: received activity progress with no ActivityId – skipping.", dbg)
    return
  end
  if not pending then
    debuglog("INCEPTION: received progress for unknown activity "
             .. actId .. " – may be stale, ignoring.", dbg)
  end

  for i = 1, #msgs do
    local msg   = msgs[i]
    local state = msg["Type"]   -- 0=Running, 1=RunningNoCancel, 2=Success, 3=Failure
    local text  = tostring(msg["Message"] or "")

    if state == 2 then
      -- Terminal: activity succeeded.
      local label = "Success"
      log("INCEPTION: activity " .. (pending and pending.label or actId)
          .. " – Success")
      safeSetUserParam(cbus_net, detail_param, label, dbg)
      _pendingActivities[actId] = nil

    elseif state == 3 then
      -- Terminal: activity failed.
      local label = "Failed: " .. text
      log("INCEPTION: activity " .. (pending and pending.label or actId)
          .. " – FAILED: " .. text)
      safeSetUserParam(cbus_net, detail_param, label, dbg)
      _pendingActivities[actId] = nil

    else
      -- Non-terminal: still running — log at debug level only.
      debuglog("INCEPTION: activity " .. (pending and pending.label or actId)
               .. " – in progress: " .. text, dbg)
    end
  end
end

-- =============================================================================
-- PUBLIC API FUNCTIONS
-- =============================================================================

-- Returns the Inception GUID for any entity by type and name.
-- Populated during entity discovery on the first Resident_Poll call.
-- Use in control scripts instead of hardcoding GUIDs:
--   inception.Control_Area(inception.GetEntityId("area", "House"), "Arm")
--   inception.Control_Door(inception.GetEntityId("door", "Garage Office Door"), "Open")
function A.GetEntityId(entityType, name)
  local typeMap = _entityIds[entityType]
  if not typeMap then
    log("INCEPTION: GetEntityId – unknown entity type '" .. tostring(entityType)
        .. "'. Has discovery run yet?")
    return nil
  end
  local id = typeMap[name]
  if not id then
    log("INCEPTION: GetEntityId – " .. tostring(entityType) .. " '"
        .. tostring(name) .. "' not found. Has discovery run yet?")
  end
  return id
end

-- Arms or disarms an alarm area and registers the activity for progress monitoring.
-- id     : area GUID — use inception.GetEntityId("area", "House")
-- C_type : "Disarm", "Arm", "ArmStay", or "ArmSleep"
-- opts   : (optional) table
--            pin      = "1234"   run the activity as the Inception user who owns this PIN. Inception checks the PIN itself:
--                                a wrong PIN makes the activity fail, and the PIN is never logged or stored here.
--            sealCheck, isolateIssues, exitDelay = true/false   (exitDelay defaults to true)
-- config_override : (optional) per-call config (cbus_network, debug_param, debug, api_url, api_token, cbus_params)
-- Returns: response table (or nil), then ok (true / false), message, activityId.
--   ok is true when Inception ACCEPTED the request; the final arm result arrives later through the poll and is written to
--   alarmstate_detail.
function A.Control_Area(id, C_type, opts, config_override)
  if not id then
    log("INCEPTION: Control_Area called with nil id – ignoring.")
    return nil, false, "no area id"
  end
  if not C_type then
    log("INCEPTION: Control_Area called with nil C_type – ignoring.")
    return nil, false, "no control type"
  end

  -- Backwards compatible: Control_Area(id, type, config_table) used to take the config as the third argument. A table with any of
  -- these keys is still treated as config; a pin / options table is not.
  if type(opts) == "table" and config_override == nil and (opts.cbus_network or opts.debug_param or opts.debug ~= nil
      or opts.api_url or opts.api_token or opts.cbus_params) and not (opts.pin or opts.sealCheck or opts.isolateIssues or opts.exitDelay ~= nil) then
    config_override, opts = opts, nil
  end
  opts = opts or {}

  local cfg = config_override or {}
  local CBUS_NETWORK = cfg.cbus_network or DEFAULT_CBUS_NETWORK
  local dbg = isDebuggingEnabled(CBUS_NETWORK, cfg.debug_param, cfg.debug)
  local detail_param = getParamName(cfg, "alarmstate_detail")

  local body_tbl = {
    Type            = "ControlArea",
    AreaControlType = C_type,
    Entity          = id,
    ExitDelay       = opts.exitDelay ~= false,
  }
  if opts.sealCheck then body_tbl.SealCheck = true end
  if opts.isolateIssues then body_tbl.TemporarilyIsolateIssues = true end
  local hasPin = opts.pin ~= nil and tostring(opts.pin) ~= ""
  if hasPin then
    body_tbl.ExecuteAsOtherUser = true
    body_tbl.OtherUserPIN       = tostring(opts.pin)
  end

  local json = require("json")
  local body = A.Inception_Post(json.encode(body_tbl), "control/area/" .. id .. "/activity", dbg, cfg.api_url, cfg.api_token, hasPin)
  body_tbl.OtherUserPIN = nil     -- the PIN lives only in the request that was just sent
  if not body then
    local msg = hasPin and "refused or no response (check the PIN and the API user's permissions)" or "no response"
    log("INCEPTION: Control_Area – " .. tostring(C_type) .. " – " .. msg)
    safeSetUserParam(CBUS_NETWORK, detail_param, "Failed: " .. msg, dbg)
    return nil, false, msg
  end

  -- Decode the ActivityResponse to get the result and the new activity ID.
  -- The activity ID is registered for progress monitoring via the long-poll.
  local response = json.pdecode(body)
  if not response then
    log("INCEPTION: Control_Area – could not decode response")
    return nil, false, "could not decode response"
  end

  local result  = response["Response"] and response["Response"]["Result"]  or "Unknown"
  local message = response["Response"] and response["Response"]["Message"] or ""
  local actId   = response["ActivityID"]

  if result == "Success" then
    log("INCEPTION: Control_Area – " .. tostring(C_type) .. " – accepted"
        .. (actId and (" (activity: " .. actId .. ")") or ""))
    -- Register for progress monitoring so arm success/failure is fed back to C-Bus.
    if actId then
      _pendingActivities[actId] = { label = C_type, since = os.time() }
    end
    return response, true, message, actId
  end

  log("INCEPTION: Control_Area – " .. tostring(C_type) .. " – FAILED: " .. message)
  safeSetUserParam(CBUS_NETWORK, detail_param, "Failed: " .. message, dbg)
  return response, false, message
end

-- Controls a door.
-- id       : door GUID — use inception.GetEntityId("door", "Garage Office Door")
-- C_type   : "Lock", "Unlock", "Open", "TimedUnlock", "Lockout",
--            "Reinstate", "ToggleLock", "MuteHeldResponse", "CancelAccessRequests"
-- timeSecs : (optional) duration in seconds for timed operations e.g. TimedUnlock
function A.Control_Door(id, C_type, timeSecs, config_override)
  if not id then
    log("INCEPTION: Control_Door called with nil id – ignoring.")
    return nil
  end
  if not C_type then
    log("INCEPTION: Control_Door called with nil C_type – ignoring.")
    return nil
  end

  local cfg = config_override or {}
  local CBUS_NETWORK = cfg.cbus_network or DEFAULT_CBUS_NETWORK
  local dbg = isDebuggingEnabled(CBUS_NETWORK, cfg.debug_param, cfg.debug)

  local json    = require("json")
  local payload = { Type = "ControlDoor", DoorControlType = C_type, Entity = id }
  if timeSecs then payload["TimeSecs"] = timeSecs end

  local body = A.Inception_Post(json.encode(payload),
                                "control/door/" .. id .. "/activity", dbg, cfg.api_url, cfg.api_token)
  if not body then
    log("INCEPTION: Control_Door – " .. tostring(C_type) .. " – no response")
    return nil
  end

  local response = json.pdecode(body)
  if not response then
    log("INCEPTION: Control_Door – could not decode response")
    return nil
  end

  local result  = response["Response"] and response["Response"]["Result"]  or "Unknown"
  local message = response["Response"] and response["Response"]["Message"] or ""

  if result == "Success" then
    log("INCEPTION: Control_Door – " .. tostring(C_type) .. " – accepted")
  else
    log("INCEPTION: Control_Door – " .. tostring(C_type)
        .. " – FAILED: " .. message)
  end

  return response
end

-- Controls an output.
-- id       : output GUID — use inception.GetEntityId("output", "CCTV")
-- C_type   : "On", "Off", "Toggle", or "Pulse"
-- timeSecs : (optional) duration in seconds — output returns to previous state
--            after this time. Applicable to On and Pulse.
function A.Control_Output(id, C_type, timeSecs, config_override)
  if not id then
    log("INCEPTION: Control_Output called with nil id – ignoring.")
    return nil
  end
  if not C_type then
    log("INCEPTION: Control_Output called with nil C_type – ignoring.")
    return nil
  end

  local cfg = config_override or {}
  local CBUS_NETWORK = cfg.cbus_network or DEFAULT_CBUS_NETWORK
  local dbg = isDebuggingEnabled(CBUS_NETWORK, cfg.debug_param, cfg.debug)

  local json    = require("json")
  local payload = { Type = "ControlOutput", OutputControlType = C_type, Entity = id }
  if timeSecs then payload["TimeSecs"] = timeSecs end

  local body = A.Inception_Post(json.encode(payload),
                                "control/output/" .. id .. "/activity", dbg, cfg.api_url, cfg.api_token)
  if not body then
    log("INCEPTION: Control_Output – " .. tostring(C_type) .. " – no response")
    return nil
  end

  local response = json.pdecode(body)
  if not response then
    log("INCEPTION: Control_Output – could not decode response")
    return nil
  end

  local result  = response["Response"] and response["Response"]["Result"]  or "Unknown"
  local message = response["Response"] and response["Response"]["Message"] or ""

  if result == "Success" then
    log("INCEPTION: Control_Output – " .. tostring(C_type) .. " – accepted")
  else
    log("INCEPTION: Control_Output – " .. tostring(C_type)
        .. " – FAILED: " .. message)
  end

  return response
end

-- Clears the entity map and re-runs discovery on the next poll cycle.
-- Call from a C-Bus event script when the Inception system has been reconfigured
-- (e.g. new zones added, entities renamed) without restarting the resident script.
function A.ResetDiscovery()
  log("INCEPTION: ResetDiscovery called – will re-discover on next poll.")
  _entityMap = nil
  _entityIds = {}
  _lastWritten, _lastWrittenAt = {}, {}
end

-- =============================================================================
-- RESIDENT POLL
-- Called on every timer tick by the C-Bus resident script.
-- =============================================================================

local function _pollOnce(config)
  _lastReplyId = "none"
  local cfg = config or {}
  local CBUS_NETWORK = cfg.cbus_network or DEFAULT_CBUS_NETWORK
  local dbg = isDebuggingEnabled(CBUS_NETWORK, cfg.debug_param, cfg.debug)
  local review_param = getParamName(cfg, "last_alarm_event")
  local detail_param = getParamName(cfg, "alarmstate_detail")

  -- ── Entity discovery ────────────────────────────────────────────────────────
  -- Runs once on the first call. Logs system info and available entities,
  -- resolves MONITOR_CONFIG names to GUIDs, and writes initial state to C-Bus.
  -- On subsequent calls this block is a no-op.
  if _entityMap == nil then
    _entityMap = _discoverEntities(cfg, CBUS_NETWORK, dbg)
    if #_entityMap == 0 then
      log("INCEPTION: no entities matched MONITOR_CONFIG – check configuration.")
    end
  end

  -- ── Backoff check ───────────────────────────────────────────────────────────
  -- Skip the poll entirely while within a backoff window caused by a previous
  -- failure. Only logged at debug level to avoid filling the log during outages.
  if os.time() < _retryAfter then
    debuglog("INCEPTION: skipping poll – backing off for another "
             .. (_retryAfter - os.time()) .. " s.", dbg)
    return
  end

  local json = require("json")

  -- ── Build long-poll payload ─────────────────────────────────────────────────
  -- Subscribe to entity state changes, live review events, and any pending
  -- activity progress updates — all in a single long-poll request.
  local subscriptions = {}

  -- Entity state subscriptions (area, door, input, output).
  -- Driven by SUBSCRIPTIONS table so no changes needed here when adding types.
  for _, entityType in ipairs(ENTITY_TYPES) do
    local sub = SUBSCRIPTIONS[entityType]
    subscriptions[#subscriptions + 1] = {
      ID          = sub.id,
      RequestType = "MonitorEntityStates",
      InputData   = { stateType = sub.stateType, timeSinceUpdate = _tsu[sub.id] },
    }
  end

  -- Live review events — streams security and access events in real time. Left out for a while after a stale reply (see
  -- _handleReviewEvents) so the long-poll can block on the other subscriptions.
  if os.time() >= _reviewMuteUntil then
    subscriptions[#subscriptions + 1] = {
      ID          = "CBUS-Review-Monitor",
      RequestType = "LiveReviewEvents",
      InputData   = {
        referenceId    = _reviewReferenceId,
        referenceTime  = _reviewReferenceTime,
        categoryFilter = REVIEW_CATEGORIES,
      },
    }
  end

  -- Activity progress — one subscription per pending arm/disarm activity. An activity that has had no final result for
  -- PENDING_ACTIVITY_TTL seconds is dropped, so a lost progress message cannot add a subscription to every poll forever.
  for actId, info in pairs(_pendingActivities) do
    if info.since and os.time() - info.since > PENDING_ACTIVITY_TTL then
      log("INCEPTION: activity " .. info.label .. " (" .. actId .. ") expired with no final result – dropping.")
      _pendingActivities[actId] = nil
    end
  end
  for actId, info in pairs(_pendingActivities) do
    subscriptions[#subscriptions + 1] = {
      ID          = "CBUS-Activity-" .. actId,
      RequestType = "ActivityProgress",
      InputData   = { activityId = actId, receivedMsgs = "" },
    }
    debuglog("INCEPTION: monitoring progress for activity "
             .. info.label .. " (" .. actId .. ")", dbg)
  end

  local payload = json.encode(subscriptions)

  -- ── Poll the API ────────────────────────────────────────────────────────────
  -- Blocks for up to HTTP_TIMEOUT_LONGPOLL seconds waiting for any event.
  -- Returns nil if nothing changed (normal) or on error (backoff applied).
  local body = A.Inception_Post(payload, "monitor-updates", dbg, cfg.api_url, cfg.api_token)
  if isempty(body) then return end

  -- ── Parse and dispatch response ─────────────────────────────────────────────
  -- The API returns one UpdateMonitorRequestResult per poll response.
  -- Dispatch to the appropriate handler based on the subscription ID.
  local result = json.pdecode(body)
  if not result then
    log("INCEPTION: failed to decode monitor-updates response – skipping.")
    return
  end

  -- One UpdateMonitorRequestResult, or (defensively) an array of them.
  local results = result
  if result["ID"] == nil and result[1] ~= nil then results = result else results = { result } end
  for _, r in ipairs(results) do
    local responseId = tostring(r["ID"] or "")
    _lastReplyId = responseId

    if responseId == "CBUS-Review-Monitor" then
      _handleReviewEvents(r, review_param, CBUS_NETWORK, dbg)

    elseif responseId:find("^CBUS%-Activity%-") then
      _handleActivityProgress(r, detail_param, CBUS_NETWORK, dbg)

    elseif r["Result"] and r["Result"]["stateData"] then
      _handleEntityStates(r, CBUS_NETWORK, dbg)

    else
      debuglog("INCEPTION: unhandled response ID: " .. responseId, dbg)
    end
  end
end

-- Seconds as a fraction where the platform allows it (socket.gettime), otherwise whole seconds.
local function now()
  local ok, sock = pcall(require, "socket")
  if ok and type(sock) == "table" and sock.gettime then return sock.gettime() end
  return os.time()
end

-- Sleeps for secs seconds using whichever sleep the platform offers; does nothing if none is available.
local function pause(secs)
  if secs <= 0 then return end
  local ok, sock = pcall(require, "socket")
  if ok and type(sock) == "table" and sock.sleep then sock.sleep(secs) return end
  if type(os.sleep) == "function" then os.sleep(secs) return end
  if type(sleep) == "function" then sleep(secs) end
end

-- Runs one poll cycle. A cycle that finishes in less than MIN_CYCLE_SECS (a backoff skip, an immediate reply, an error) is padded to
-- that length. The resident script is re-run as soon as it returns, so without this any quick return becomes a busy loop.
function A.Resident_Poll(config)
  local started = now()
  local ok, err = pcall(_pollOnce, config)
  if not ok then log("INCEPTION: poll error – " .. tostring(err)) end
  local took = now() - started
  if took < MIN_CYCLE_SECS then
    _fastCount = _fastCount + 1
    -- A healthy long-poll blocks. Many instant replies in a row mean something is repeating: say which subscription answered.
    if _fastCount >= 20 and os.time() - _fastLoggedAt > REWRITE_AFTER_SECS then
      _fastLoggedAt = os.time()
      log("INCEPTION: " .. _fastCount .. " polls in a row returned at once (last answer: " .. tostring(_lastReplyId)
          .. "). The poll is being slowed to one per " .. MIN_CYCLE_SECS .. " s.")
    end
  else
    _fastCount = 0
  end
  pause(MIN_CYCLE_SECS - took)
end

-- Return the module as well as registering the global, so BOTH styles work:
--   local inception = require("user.inception")    -- uses the returned table
--   require("user.inception"); inception.Resident_Poll()   -- uses the global
return A
