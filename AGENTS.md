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
line per program. `could not sign` means the build stayed ad hoc and macOS
will ask for its grants again; say so. `make release-dist` refuses to package
a build without that signature.

Do not replace the installed LaunchDaemon `loadmond`, and do not sudo, unless
the user explicitly asks. The `loadmon-api` LaunchAgent is the only writer of
`loadmon.sqlite`; `writer=` is always `user`. Report the `installed=` and
`rows=` fields too: `installed` is when the running binary was installed, and
`rows` is the row-operation count reported for the last committed minute-write
batch, normally five folds (catch-up or retries can make it larger), including
attempted inserts that made no change. It is kept only in memory: it resets to
0 on restart until this daemon's first batch commits, and is not a count of
stored rows or a single minute's writes. The log is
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
