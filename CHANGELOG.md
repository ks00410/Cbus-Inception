# Changelog

All notable changes to this project will be documented in this file.
Format based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/), following [Semantic Versioning](https://semver.org/).

## Keypad script 0.3.0 draft - 2026-12-22
- `script_event_keypad.lua` takes its key presses from the number User Parameter `keypad_key` (tag 6006) in place of lighting group 121, which is a real relay channel next to the door locks. Install as an event script on that parameter.

## [1.1.2] - 2026-12-22
### Fixed
- `GET error 404 on api/v1/system-info` at startup. `API_ROOT` already ends in `/api/v1`, and the library added `api/v1/` again, so the request went to `/api/v1/api/v1/system-info`. The call is now `system-info`, like the other endpoints. The system name and serial number are logged at startup again. Monitoring was never affected: the 404 only cost that one log line.

## [1.1.1] - 2026-12-22
### Fixed
- `inception.lua` now ends with `return A`. Without it `require("user.inception")` returns `true`, so a resident script written as `local inception = require("user.inception")` stopped with "attempt to index local 'inception' (a boolean value)". The global `inception` is still set, so the older `require(...)` then `inception.Resident_Poll()` style also works.
- `Resident-LongPoll.lua` uses the returned module, falls back to the global, and logs a clear message instead of failing if the library did not load.

## [1.1.0] - 2026-12-21
### Added
- `Control_Area(id, type, opts)`: `opts.pin` runs the activity as the Inception user who owns that PIN (`ExecuteAsOtherUser` / `OtherUserPIN`). Inception checks the PIN, so no code is stored on the controller. Also `opts.sealCheck`, `opts.isolateIssues`, `opts.exitDelay`.
- `Control_Area` now also returns `accepted`, a message and the activity id after the response.
- `script_event_keypad.lua` (draft): a dashboard keypad that collects digits on a lighting group and passes them to Inception as a PIN.
- `inception.lua` carries a version header and changelog.

### Changed
- A request that carries a PIN is never written to the log, even with debug on (the request, the response and the error text).
- A rejected control request (HTTP 4xx other than the monitor poll) no longer starts the offline backoff, so a wrong PIN cannot stop state monitoring. Network errors and 5xx still back off.
- Arm and disarm activities with no final result expire after 300 seconds, so a lost progress message no longer adds a subscription to every poll.
- Debug logging also accepts `1` (a C-Bus boolean user parameter).

### Compatibility
- `Control_Area(id, type, config_table)` (config as the third argument) still works.
- Tested offline only: a Lua harness with stubbed controller globals and a fake HTTP layer, against both the old and new library. Not run against a real Inception system.

## [1.0.0] - 2026-11-06
### Added
- `README.md` covering setup, secrets, C-Bus user parameters, configuration, control functions and the endpoints used.
- This changelog. The Lua scripts carry no version header yet, so 1.0.0 marks the first documented release of the existing code.
