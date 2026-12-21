-- =============================================================================
-- SCRIPT: script_event_keypad.lua
-- VERSION: 0.3.0 DRAFT (2026-12-22)
-- STATUS: NOT INSTALLED, never run against the real alarm. Test it only with the owner present: a wrong PIN first, then arm and disarm.
-- DESCRIPTION: Event script behind the dashboard's Security keypad. The page's buttons write a code to ONE User Parameter, the number
--              keypad_key (tag 6006), a virtual mailbox with no hardware behind it (it replaces lighting group 121, a real relay
--              channel next to the door locks). This is the "keypress mailbox" technique from
--              https://www.cbusforums.com/threads/build-a-string-via-the-visualisation.11014/ : each press writes a level, this script
--              reads it, builds the entered digits in storage and writes RESET_LEVEL back so the same key can be pressed twice.
--                level 1..9   digits 1..9           level 10   digit 0
--                level 11     clear                 level 12   backspace
--                level 21     arm away              level 22   arm stay
--                level 23     night (sleep arm)     level 24   disarm
--              NO CODE IS STORED HERE. On arm or disarm the digits are passed to Inception as the user's PIN
--              (ControlArea with ExecuteAsOtherUser / OtherUserPIN). Inception checks the PIN against its own users and records the
--              action under that user; a wrong PIN makes the activity fail and nothing changes. The result is written by the library to
--              alarmstate_detail.
--              The digits live only in this controller's script storage, are cleared as soon as they are used (or after TIMEOUT_S), are
--              never logged, and the page shows only dots.
-- NEEDS: user_library Inception (inception.lua 1.1.0 or later: Control_Area takes a PIN), the number User Parameter keypad_key (tag 6006) and a
--        text User Parameter alarm_keypad (tag 6004, shows one dot per digit), and an Inception API user whose profile may arm and disarm.
-- INSTALL: event script, type "User parameter", object keypad_key (network 0, tag 6006), fires on every write.
-- ASSUMPTIONS (to test): the event script fires on every write to keypad_key, including a repeat of the same value (the reset to
--        RESET_LEVEL between presses is what makes a repeated digit fire); `storage` exists in event scripts (the forum thread uses it);
--        the area is named "House"; Inception accepts ExecuteAsOtherUser for the API user (documented, untested here).
-- CHANGELOG:
--   v0.3.0 DRAFT (2026-12-22): Mailbox is the User Parameter keypad_key (tag 6006), not lighting group 121 (a relay channel). Uses
--                              GetUserParam / SetUserParam in place of the lighting calls.
--   v0.2.0 DRAFT (2026-12-21): Pass the PIN to Inception instead of checking a code held on the controller (no secret to keep). Needs
--                              inception.lua 1.1.0. A version check stops the script cleanly with a log line if the library is older.
--   v0.1.0 DRAFT (2026-12-21): First draft (code held in user.secrets).
-- =============================================================================
local KEY_PARAM      = "keypad_key"   -- the keypad mailbox: a number User Parameter on network 0
local RESET_LEVEL    = 50         -- written back after every press so the next press is a change
local PIN_MIN, PIN_MAX = 4, 8     -- digits accepted; Inception decides whether the PIN is valid
local TIMEOUT_S      = 30         -- digits entered more than this long ago are dropped
local MAX_TRIES      = 3          -- refused requests in a row before the keypad locks
local LOCKOUT_S      = 60
local AREA_NAME      = "House"
local MASK_PARAM     = "alarm_keypad"
local DEBUG          = false      -- true: log presses (never the digits)

require("user.Inception")

local function dbg(msg) if DEBUG then log("KEYPAD: " .. tostring(msg)) end end

local function setMask(n)
  local ok = pcall(SetUserParam, 0, MASK_PARAM, string.rep("\226\151\143", n))   -- one filled circle per digit
  if not ok then dbg("mask parameter missing") end
end

local function clearAll()
  storage.set("kp_pin", nil); storage.set("kp_time", nil); setMask(0)
end

local level = tonumber(event.getvalue())
if level == nil or level == RESET_LEVEL or level == 0 then return end   -- our own write-back (or the idle value)

-- Stop cleanly if the library cannot take a PIN (the old library has no GetEntityId and ignores the options table).
if not (inception and inception.GetEntityId and inception.Control_Area) then
  log("KEYPAD: the Inception library is missing or too old (needs 1.1.0) - ignoring key press.")
  pcall(SetUserParam, 0, KEY_PARAM, RESET_LEVEL)
  return
end

local now   = os.time()
local pin   = storage.get("kp_pin") or ""
local stamp = storage.get("kp_time")
if stamp and now - stamp > TIMEOUT_S then pin = "" end

local KIND = { [21] = "Arm", [22] = "ArmStay", [23] = "ArmSleep", [24] = "Disarm" }

local locked = storage.get("kp_lock")
if locked and now < locked then
  dbg("locked")
elseif level >= 1 and level <= 10 and #pin < PIN_MAX then
  pin = pin .. tostring(level == 10 and 0 or level)
  storage.set("kp_pin", pin); storage.set("kp_time", now); setMask(#pin)
elseif level == 11 then
  clearAll(); pin = ""
elseif level == 12 then
  pin = pin:sub(1, -2)
  storage.set("kp_pin", pin); storage.set("kp_time", now); setMask(#pin)
elseif KIND[level] then
  if #pin >= PIN_MIN then
    local areaId = inception.GetEntityId("area", AREA_NAME)
    local _, accepted, message = inception.Control_Area(areaId, KIND[level], { pin = pin })
    if accepted then
      storage.set("kp_tries", 0)
    else
      local tries = (storage.get("kp_tries") or 0) + 1
      storage.set("kp_tries", tries)
      log("KEYPAD: request refused (" .. tries .. " of " .. MAX_TRIES .. "): " .. tostring(message))
      if tries >= MAX_TRIES then storage.set("kp_lock", now + LOCKOUT_S); storage.set("kp_tries", 0) end
    end
  else
    dbg("too few digits")
  end
  pin = nil
  clearAll()
end

pcall(SetUserParam, 0, KEY_PARAM, RESET_LEVEL)     -- ready for the next press (forum technique)
