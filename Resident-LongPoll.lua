--[[
  Resident Polling Script for Inner Range Inception Security & Access Control
  Script Type: Resident Script (Sleep interval: 0 or 1 second — uses HTTP long-polling; the library paces itself to one cycle a second at most)
  Description: Continuously monitors Inception state updates (areas, doors, inputs, outputs),
               live review events, and activity progress, synchronizing them with C-Bus User Parameters.

  C-Bus User Parameters to create in your C-Bus project / LogicMachine:
    - Debug Logging (Boolean)
    - last_alarm_event (String)
    - alarmstate_detail (String)
    - Area states e.g. alarmstate (String)
    - Door states e.g. garagedoor (String)
    - Input states e.g. security_zone1, security_zone2 (String)
    - Output states e.g. cctv_output (String)
--]]

-- require() returns the module (inception.lua 1.1.1 and later). The global is also set, so fall back to it if an older copy is deployed.
local loaded = require("user.inception")
local inception = (type(loaded) == "table" and loaded) or _G.inception

-- =============================================================================
-- CONFIGURATION
-- =============================================================================
local config = {
  cbus_network = "Ethernet",       -- C-Bus Network name or ID (default: "Ethernet")
  debug_param  = "Debug Logging",  -- C-Bus UserParam for debug toggle (boolean)
  debug        = false,            -- Explicit script debug override (true/false)
  param_prefix = "",               -- Optional prefix for user parameters

  -- (Optional) Explicit UserParam mapping overrides
  cbus_params = {
    -- last_alarm_event  = "Alarm_LastEvent",
    -- alarmstate_detail = "Alarm_Detail",
  },

  -- (Optional) Override or define monitored entities dynamically:
  monitor = {
    areas = {
      { name = "House",              param = "alarmstate"     },
    },
    doors = {
      { name = "Garage Office Door", param = "garagedoor"     },
    },
    inputs = {
      { name = "Hallway",            param = "security_zone1" },
      { name = "Lounge",             param = "security_zone2" },
    },
    outputs = {
      { name = "CCTV",               param = "cctv_output"    },
    },
  }
}

-- Execute single long-poll cycle
if type(inception) ~= "table" then
  log("INCEPTION: library did not load (user.inception returned " .. tostring(loaded) .. ") - check the library script name and its errors.")
  return
end
inception.Resident_Poll(config)
