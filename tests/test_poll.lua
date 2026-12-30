-- Offline test for inception.lua 1.3.0: the review reference follows the documented API (ID + ReferenceTime), no pause or loop.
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
local function lastReview() return hasReview(posts[#posts].body.__payload) end
-- Events as Inception sends them: the id field is "ID" (Inner Range's Postman example reads lastMsg.ID), ReferenceTime is a string.
local function ev(id, desc, t) return { ID = id, Description = desc, When = "2026-12-31T10:00:0" .. id, ReferenceTime = t, Who = "" } end
local E1 = ev("1", "Door Locked",   "639000000000000001")
local E2 = ev("2", "Door Unlocked", "639000000000000005")
local E3 = ev("3", "Door Opened",   "639000000000000009")

-- 1. a fresh subscription sends empty reference tokens
mode = "empty"; A.Resident_Poll(cfg)
local r = lastReview()
check(r ~= nil and r.InputData.referenceId == "" and r.InputData.referenceTime == "", "first review request has empty references")

-- 2. the newest event is written and BOTH reference tokens are sent back exactly as received (the 1.2.0 bug: referenceId stayed empty)
mode = "review"; reply = function(p) return { ID = "CBUS-Review-Monitor", Result = { E1, E2 } } end
A.Resident_Poll(cfg)
check(params.last_alarm_event and params.last_alarm_event:find("Door Unlocked", 1, true), "newest (last) event is written")
mode = "empty"; A.Resident_Poll(cfg)
r = lastReview()
check(r.InputData.referenceId == "2", "referenceId is the newest event's ID (" .. tostring(r.InputData.referenceId) .. ")")
check(r.InputData.referenceTime == "639000000000000005", "referenceTime is sent back unchanged (" .. tostring(r.InputData.referenceTime) .. ")")

-- 3. the review subscription is never paused, and no "already sent" line is logged
for _ = 1, 5 do A.Resident_Poll(cfg) end
check(lastReview() ~= nil, "the review subscription is in every request")
local noise = 0; for _, l in ipairs(logs) do if l:find("already sent", 1, true) then noise = noise + 1 end end
check(noise == 0, "no 'already sent' log lines")

-- 4. the same event again (if a server ever repeats it) writes nothing
mode = "review"; reply = function(p) return { ID = "CBUS-Review-Monitor", Result = { E2 } } end
sets = 0; A.Resident_Poll(cfg)
check(sets == 0, "a repeated event writes nothing (" .. sets .. ")")

-- 5. a newer event is written and becomes the reference
reply = function(p) return { ID = "CBUS-Review-Monitor", Result = { E3 } } end
A.Resident_Poll(cfg)
check(params.last_alarm_event:find("Door Opened", 1, true) ~= nil, "a newer event is written")
mode = "empty"; A.Resident_Poll(cfg)
check(lastReview().InputData.referenceId == "3", "reference moves to the newer event")

-- 6. an event without ID or ReferenceTime is reported once, not looped on silently
package.loaded["inception"] = nil
A = dofile("inception.lua"); logs = {}
mode = "empty"; A.Resident_Poll(cfg)
mode = "review"; reply = function(p) return { ID = "CBUS-Review-Monitor", Result = { { Description = "x" } } } end
A.Resident_Poll(cfg); A.Resident_Poll(cfg)
local warn = 0; for _, l in ipairs(logs) do if l:find("no ID or ReferenceTime", 1, true) then warn = warn + 1 end end
check(warn == 1, "a review event without reference fields is logged once (" .. warn .. ")")

-- 7. a fast cycle is still padded to about 1 s (safety net, not the fix)
sleeps = {}; A.Resident_Poll(cfg)
check(#sleeps == 1 and sleeps[1] > 0.5 and sleeps[1] <= 1, "a fast cycle is padded to about 1 s (" .. tostring(sleeps[1]) .. ")")

-- 8. entity state replies write only on change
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

-- 9. an error in the poll is caught and logged, and the cycle is still padded
package.preload["socket.http"] = function() return { request = function() error("boom") end, TIMEOUT = 0 } end
package.loaded["socket.http"] = nil
package.loaded["inception"] = nil
A = dofile("inception.lua"); logs = {}; sleeps = {}
A.Resident_Poll(cfg)
check(#sleeps == 1 and logs[#logs] and logs[#logs]:find("poll error", 1, true), "an error is logged and the cycle is padded")

print(fails == 0 and "ALL PASSED" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
