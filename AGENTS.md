# Loadmon

## Delivery

A change that affects the running monitor or its API is not done at the
commit. Deploy it in the same turn. Do not wait for a separate deploy
request. A documentation change that does not affect the running program
needs no deploy.

This is local. It is not a push, a pull request, or a release.

1. From this repo, run `make supervise`. That builds the release binary and
   (re)loads the LaunchAgent `com.marcelocantos.loadmon`
   (`launchd/install.sh`). A restart without a rebuild is
   `launchctl kickstart -k gui/$(id -u)/com.marcelocantos.loadmon`
   (or `svc restart loadmon`).
2. When the menu-bar app changed, run `make run` as well. That rebuilds
   `.build/Loadmon.app`, quits the running Loadmon, and opens the new one.
3. Confirm `launchctl print gui/$(id -u)/com.marcelocantos.loadmon` shows
   `state = running` (or `svc status loadmon`) and
   `GET http://127.0.0.1:18746/health` answers. Report the pid and the
   `writer=` field.

Both steps sign what they install with Canticode's Developer ID under fixed
identifiers (`scripts/sign.sh`: `com.marcelocantos.loadmon-api`,
`…loadmonctl`, `…loadmond`, and the app as `com.marcelocantos.loadmon`), so
macOS privacy grants survive a rebuild. Check the output for a `signed …`
line per program. If the identity is missing or signing fails, `sign.sh`
exits 1 and `make supervise` / `make app` stop before installing anything: an
ad hoc build makes macOS ask for every grant again. `LOADMON_ALLOW_ADHOC=1`
overrides that on a machine without the identity; say so if you use it.
`make release-dist` refuses to package a build without that signature.

The census, the project lookup and the startup privacy probe leave alone what
would raise a privacy prompt loadmon does not need (`PathAccess.swift`): the
Photos and Music libraries, other apps' containers and the Mail, Messages and
Safari folders (`PrivacyPaths`), and everything under `/Volumes/` unless Full
Disk Access is already granted (`VolumeAccess`; not even a `stat`). Docker's
VM disk under `~/Library/Containers` is therefore not in the census.

Do not replace the installed LaunchDaemon `loadmond`, and do not sudo, unless
the user explicitly asks. The `loadmon-api` LaunchAgent is the only writer of
`loadmon.sqlite`; `writer=` is always `user`. Report the `installed=` and
`rows=` fields too: `installed` is when the running binary was installed, and
`rows` is the row-operation count from the most recent capture indexing pass
that committed, including attempted inserts that made no change. System
samples are indexed every fold, and workload folds are normally indexed
every five folds. The count resets to 0 on restart until an indexing pass
commits. The log is
`~/.local/var/log/loadmon.log`.

## Design

`docs/design.md` is the plan this repo is executing, phase by phase, as the
targets under 🎯T2. Read its section 2 before working on any of them. Develop
against a second daemon with `--data-dir` and another `--addr` port, never
against the live data directory.

## Gates

profile: base

override:
  - pr-workflow: skip
