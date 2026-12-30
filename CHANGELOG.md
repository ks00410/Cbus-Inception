# Changelog

All notable changes to this project will be documented in this file.
Format based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/), following [Semantic Versioning](https://semver.org/).

## [1.3.0] - 2026-12-31
### Fixed
- **Root cause of the review-monitor loop.** The library read a review event's id as `Id`, but Inception sends `ID` (Inner Range's own Postman collection reads `lastMsg.ID`; the field list on the API page says `Id`). `referenceId` was therefore always sent empty. The API uses an event as the reference only when both `referenceId` and `referenceTime` are valid, so it answered every poll at once with the newest event. That was the 1.1.x CPU loop, and in 1.2.0 it showed as "review monitor returned only events it had already sent - pausing it for 30 s".
- The id is read as `ID` (or `Id`), and `ReferenceTime` is sent back exactly as received, as the API page and the Postman example do.
### Removed
- The 1.2.0 workarounds: the tick-count comparison, the 30-second pause of the review subscription and its log line. The review feed is never paused now.
### Kept
- The 1-second minimum poll cycle and the change-only writes, as a safety net. With correct references the server holds each request until something changes, so neither should normally act.
- A review event without `ID` or `ReferenceTime` is logged once, so a firmware change to these fields shows up.
### Tests
- `tests/test_poll.lua` rewritten around the documented reference: empty references on a fresh subscription, both tokens sent back unchanged, no pause, a repeated ID writes nothing, a newer event moves the reference, a missing field is logged once. The 1.2.0 library fails at "referenceId is the newest event's ID".

## [1.2.0] - 2026-12-30
### Fixed
- A poll loop that never waited. The live review monitor answered at once with an event it had already sent, so the resident script ran back to back: about a quarter of the controller's CPU, a new TCP connection per request, and `last_alarm_event` rewritten every second with the same text. Nothing was logged, because every reply counted as a success.
  - The newest review event is chosen by its tick time, not by its place in the reply, and the reference tokens only move forward.
  - A review reply with nothing newer than the reference is stale: nothing is written, one line is logged (at most every 10 minutes), and the review subscription is left out of the poll for 30 seconds so the long-poll can block again.
  - Every poll cycle that returns in under 1 second is padded to 1 second, so no server behaviour can turn the resident into a busy loop. A cycle that raises an error is caught and logged.
  - 20 instant replies in a row log one line naming the subscription that answered.
### Changed
- Area, door, input, output and review text are written to C-Bus only when the value changes (and again after 10 minutes). Each write is a bus write that is pushed to dashboards. Control functions still write their result every time.
- A reply that holds an array of results is handled as well as a single result.
### Notes
- Root cause not yet proven on the wire. The Inception documentation says the reference event is excluded from a reply, so the likely causes are a reference that does not match the server's value, or a tick count that loses digits when it is decoded as a number (`ReferenceTime` is sent as text from protocol version 15; the deprecated `WhenTicks` is an integer too large for a Lua number to hold exactly). The 1.2.0 guards stop the loop whichever it is. Turn on `Debug Logging` for about ten seconds to see the events involved.
- Tested offline only (`luajit tests/test_poll.lua`): a fake Inception server that answers the review subscription at once, as in the fault. The 1.1.2 library fails 7 of the 12 checks.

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
