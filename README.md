# Inception — C-Bus Integration

Local LAN integration between an [Inner Range Inception](https://www.innerrange.com/) security and access control
system and a Clipsal C-Bus 5500AC2 / 5500NAC2 / LogicMachine controller, using the Inception REST API.

State changes arrive by HTTP long-polling, so updates reach C-Bus within about a second.
No cloud connection is required.

## Files

| File | Purpose |
|---|---|
| `inception.lua` | User Library — load as `user.inception` (returns the module and also sets the global `inception`) |
| `Resident-LongPoll.lua` | Resident script — holds the configuration and runs one long-poll cycle |
| `script_event_keypad.lua` | Event script (draft) — a keypad for a dashboard page: collects digits written to the `keypad_key` parameter and passes them to Inception as a PIN |

## Features

- Monitors areas, doors, inputs (zones) and outputs, and writes decoded states to C-Bus user parameters.
- Streams live security and access review events into a single user parameter.
- Arms and disarms areas, with success or failure fed back to C-Bus.
- Controls doors (lock, unlock, open, timed unlock, lockout and more) and outputs (on, off, toggle, pulse).
- Discovers entities by name at startup, so no GUIDs are needed in your configuration.
- Backs off exponentially (30 s, 60 s, 120 s, then 300 s) when Inception is unreachable.
- Never runs faster than one request a second, even if the server answers at once, and writes a value to C-Bus only when it changes.

## How it works

The resident script calls `inception.Resident_Poll(config)`. On the first call the library:

1. Logs the Inception system name and serial number.
2. Logs every area, door, input and output visible to the API user.
3. Matches the names in your `monitor` table to Inception entities and writes their current state to C-Bus.

Each later call sends one `POST /monitor-updates` request. The server holds it for up to 60 seconds
and replies as soon as a subscribed state changes. An empty reply after 60 seconds is normal.

Each request subscribes to:

- Entity states for areas, doors, inputs and outputs.
- Live review events (`Security,Access` categories).
- Progress of any pending arm/disarm activities.

States are Inception bitmasks decoded into dash-separated text, for example `Armed - Away Arm`,
`Locked - Closed` or `Sealed`.

## Setup

### 1. Inception API user

In the Inception web interface, create an API user under **System → Users → API Users** and copy its token.
The token is static until you revoke it.

### 2. Secrets

Add the following to `user.secrets` on the controller:

```lua
secrets.inception = {
  API_ROOT  = "http://192.168.1.x/api/v1",
  api_token = "your-token-here",
}
```

Top-level `secrets.API_ROOT` and `secrets.api_token` also work.

### 3. C-Bus user parameters

Create these as String parameters on the network named in `cbus_network` (default `Ethernet`):

| Parameter | Type | Receives |
|---|---|---|
| `Debug Logging` | Boolean | Set to 1 for verbose logging |
| `last_alarm_event` | String | Most recent security or access event |
| `alarmstate_detail` | String | Result of the last arm/disarm activity |

Then create one String parameter for each entry in the `monitor` table. The defaults are:

| Parameter | Entity | Example value |
|---|---|---|
| `alarmstate` | Area "House" | `Armed - Away Arm` |
| `garagedoor` | Door "Garage Office Door" | `Locked - Closed` |
| `security_zone1` | Input "Hallway" | `Sealed` |
| `security_zone2` | Input "Lounge" | `Active` |
| `cctv_output` | Output "CCTV" | `Off` |

A missing parameter is logged once and skipped. It does not stop the script.

### 4. Scripts

1. Load `inception.lua` as a User Library named `inception`.
2. Create a Resident script with a sleep interval of **0 or 1 second**. Paste `Resident-LongPoll.lua`.
3. Edit the `monitor` table so the entity names match your Inception system exactly.

## Configuration

Everything you change lives in the `config` table in `Resident-LongPoll.lua`:

| Key | Default | Purpose |
|---|---|---|
| `cbus_network` | `"Ethernet"` | C-Bus network that owns the user parameters |
| `debug_param` | `"Debug Logging"` | User parameter that toggles debug logging |
| `debug` | `false` | Force debug logging on from the script |
| `param_prefix` | `""` | Prefix added to the fixed and monitored parameter names |
| `cbus_params` | `{}` | Rename `last_alarm_event` or `alarmstate_detail` |
| `monitor` | see above | Entities to monitor, as `areas`, `doors`, `inputs` and `outputs` lists of `{ name, param }` |
| `api_url`, `api_token` | from secrets | Override the secrets values |

## Control

From any C-Bus event script, look up an entity by type and name, then control it:

```lua
require("user.inception")

inception.Control_Area(inception.GetEntityId("area", "House"), "Arm")
inception.Control_Door(inception.GetEntityId("door", "Garage Office Door"), "Open")
inception.Control_Door(inception.GetEntityId("door", "Garage Office Door"), "TimedUnlock", 10)
inception.Control_Output(inception.GetEntityId("output", "CCTV"), "On")
```

| Function | Control types |
|---|---|
| `Control_Area(id, type, opts)` | `Arm`, `ArmStay`, `ArmSleep`, `Disarm` |
| `Control_Door(id, type, timeSecs)` | `Lock`, `Unlock`, `Open`, `TimedUnlock`, `Lockout`, `Reinstate`, `ToggleLock`, `MuteHeldResponse`, `CancelAccessRequests` |
| `Control_Output(id, type, timeSecs)` | `On`, `Off`, `Toggle`, `Pulse` |

`GetEntityId` only works after the resident script has completed discovery.
If you rename or add entities in Inception, call `inception.ResetDiscovery()` to rediscover on the next poll.

### Arming with a PIN

`Control_Area` takes an optional `opts` table. With `pin`, Inception runs the activity as the user who owns that PIN (the REST API's
`ExecuteAsOtherUser` and `OtherUserPIN`), so the controller never holds a code:

```lua
local resp, accepted, message = inception.Control_Area(inception.GetEntityId("area", "House"), "Disarm", { pin = "1234" })
```

It returns the response, then `accepted` (true when Inception took the request), a message and the activity id. A wrong PIN makes the
request fail and nothing changes. Other options: `sealCheck`, `isolateIssues`, `exitDelay` (default true). The PIN is never written to
the log, even with debug on. The final arm result still arrives later through the poll and goes to `alarmstate_detail`.
`script_event_keypad.lua` shows a keypad built on this.

Each control function takes an optional `config_override` table as its last argument, with the same
connection keys as `config` (`cbus_network`, `debug_param`, `debug`, `api_url`, `api_token`).

## Inception endpoints used

| Endpoint | Purpose |
|---|---|
| `GET {API_ROOT}/system-info` | System name and serial number, at startup (`API_ROOT` already ends in `/api/v1`) |
| `GET /control/{area,door,input,output}/summary` | Entity discovery and initial state |
| `POST /monitor-updates` | Long-poll subscription |
| `POST /control/{area,door,output}/{id}/activity` | Arm/disarm and door and output control |

## Notes

- **Entity names must match exactly.** A name that Inception does not recognise is logged as a warning at startup and then ignored.
- **API user permissions.** The startup log lists every entity visible to the API user. If one is missing, check the user's permissions in Inception.
- **Timeouts.** Normal requests time out after 10 seconds. The long-poll request waits up to 61 seconds.
- **Rejected requests do not take the integration offline.** A 4xx answer to a control request (bad PIN, no permission) is logged and recorded in `alarmstate_detail`, but does not start the backoff. Network errors and 5xx responses still do.
- **Lost progress messages expire.** An arm or disarm activity with no final result after 300 seconds is dropped from the poll.
- **Arm results are asynchronous.** `Control_Area` returns when Inception accepts the request. The final result arrives through the long-poll and is written to `alarmstate_detail`.
