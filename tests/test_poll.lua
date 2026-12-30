-- Offline test for inception.lua 1.2.0: the review monitor must not turn the poll into a busy loop.
-- Run from the repo root: luajit tests/test_poll.lua
package.path = "./?.lua;" .. package.path
local params, logs, sets, sleeps, posts = {}, {}, 0, {}, {}
log = function(m) logs[#logs + 1] = m end
GetUserParam = function(net, name) return params[name] end
SetUserParam = function(net, name, v) sets = sets + 1; params[name] = v end
os.sleep = function(s) sleeps[#sleeps + 1] = s end
bit = bit or require("bit")

-- minimal JSON: only what the library sends and the fake server returns (tables are passed through as Lua tables)
local JSON = { encode = function(t) return { __payload = t } end,
               decode = function(x) return type(x) == "table" and x.__body or nil end }
JSON.pdecode = function(x) if type(x) == "table" then return x.__body end return nil end
package.preload["json"] = function() return JSON end
package.preload["user.secrets"] = function() return { inception = { API_ROOT = "http://x/api/v1", api_token = "T" } } end

-- fake server: scripted replies for monitor-updates, fixed summaries for discovery
local mode, reply = "empty", nil
local function summary(key, name) return { __body = { [key] = { { EntityInfo = { Name = name, ID = "id-" .. name }, CurrentState = 0 } } } } end
package.preload["socket.http"] = function()
  return { request = function(r)
    posts[#posts + 1] = r
    if r.method == "GET" then
      local u = r.url
      local b
      if u:find("system%-info") then b = { __body = { SystemName = "S", SerialNumber = "1" } }
      elseif u:find("area") then b = summary("Areas", "House")
      elseif u:find("door") then b = summary("Doors", "Garage Office Door")
      elseif u:find("input") then b = summary("Inputs", "Hallway")
      elseif u:find("output") then b = summary("Outputs", "CCTV") end
      return b, 200, {}, "OK"
    end
    local payload = r.body and r.body.__payload
    if mode == "empty" then return "", 200, {}, "OK" end
    return { __body = reply(payload) }, 200, {}, "OK"
  end, TIMEOUT = 0 }
end

local A = dofile("inception.lua")
local fails = 0
local function check(c, m) if not c then fails = fails + 1; print("FAIL: " .. m) else print("ok:   " .. m) end end
local cfg = { monitor = { areas = { { name = "House", param = "alarmstate" } }, doors = {}, inputs = {}, outputs = {} } }

local function hasReview(payload) for _, s in ipairs(payload) do if s.ID == "CBUS-Review-Monitor" then return s end end end
local EV = { Id = "e1", Description = "Door Locked", When = "2026-12-30T13:46:57", ReferenceTime = "639000000000000001", Who = "" }

-- 1. normal long poll: an empty reply writes nothing and sends the review subscription
mode = "empty"; A.Resident_Poll(cfg)
check(hasReview(posts[#posts].body.__payload) ~= nil, "review subscription is sent on a normal poll")

-- 2. the first review event is accepted and written once
mode = "review"
reply = function(p) return { ID = "CBUS-Review-Monitor", Result = { EV } } end
sets = 0; A.Resident_Poll(cfg)
check(params.last_alarm_event and params.last_alarm_event:find("Door Locked", 1, true), "first review event is written")

-- 3. the server keeps answering at once with the same event (the spin): nothing more is written, the review subscription is dropped
sets = 0; logs = {}
A.Resident_Poll(cfg)
check(sets == 0, "an event already sent is not written again (" .. sets .. " writes)")
check(#logs == 1 and logs[1]:find("already sent", 1, true), "the stale reply is logged once")
A.Resident_Poll(cfg); A.Resident_Poll(cfg)
check(#logs == 1, "repeats are not logged again (" .. #logs .. " lines)")
check(hasReview(posts[#posts].body.__payload) == nil, "the review subscription is left out while muted")

-- 4. every cycle is padded to MIN_CYCLE_SECS when the reply is instant (no sleep function reports the real wait; the pad is 1 s)
sleeps = {}; A.Resident_Poll(cfg)
check(#sleeps == 1 and sleeps[1] > 0.5 and sleeps[1] <= 1, "a fast cycle is padded to about 1 s (" .. tostring(sleeps[1]) .. ")")

-- 5. reply order: the newest event is chosen by tick, not by position
local mutedPast = false
mode = "review"
local older = { Id = "e0", Description = "Door Unlocked", When = "t0", ReferenceTime = "639000000000000000" }
local newer = { Id = "e2", Description = "Door Opened", When = "t2", ReferenceTime = "639000000000000009" }
reply = function(p) return { ID = "CBUS-Review-Monitor", Result = { newer, older } } end
-- unmute by loading a fresh copy of the library state
package.loaded["inception"] = nil
A = dofile("inception.lua")
params = {}; mode = "empty"; A.Resident_Poll(cfg)
mode = "review"; reply = function(p) return { ID = "CBUS-Review-Monitor", Result = { newer, older } } end
A.Resident_Poll(cfg)
check(params.last_alarm_event and params.last_alarm_event:find("Door Opened", 1, true), "newest event wins even when listed first")

-- 6. a genuinely newer event after that is written
local newest = { Id = "e3", Description = "Door Closed", When = "t3", ReferenceTime = "639000000000000020" }
package.loaded["inception"] = nil
A = dofile("inception.lua")
mode = "review"; reply = function(p) return { ID = "CBUS-Review-Monitor", Result = { older } } end
A.Resident_Poll(cfg)  -- accepted as first
reply = function(p) return { ID = "CBUS-Review-Monitor", Result = { newest } } end
A.Resident_Poll(cfg)
check(params.last_alarm_event:find("Door Closed", 1, true) ~= nil, "a newer event is accepted")

-- 7. entity state replies write only on change
package.loaded["inception"] = nil
A = dofile("inception.lua")
local state = 1
reply = function(p) return { ID = "CBUS-Areas-Monitor", Result = { updateTime = "5", stateData = { { ID = "id-House", PublicState = state } } } } end
mode = "empty"; A.Resident_Poll(cfg)
mode = "state"; sets = 0; A.Resident_Poll(cfg); local first = sets
sets = 0; A.Resident_Poll(cfg)
check(first >= 1 and sets == 0, "an unchanged area state is not written again (" .. first .. " then " .. sets .. ")")
state = 2; sets = 0; A.Resident_Poll(cfg)
check(sets == 1, "a changed area state is written (" .. sets .. ")")

-- 8. an error in the poll is caught and logged, and the cycle is still padded
package.preload["socket.http"] = function() return { request = function() error("boom") end, TIMEOUT = 0 } end
package.loaded["socket.http"] = nil
package.loaded["inception"] = nil
A = dofile("inception.lua"); logs = {}; sleeps = {}
A.Resident_Poll(cfg)
check(#sleeps == 1 and logs[#logs] and logs[#logs]:find("poll error", 1, true), "an error is logged and the cycle is padded")

print(fails == 0 and "ALL PASSED" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
