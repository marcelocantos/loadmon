# Loadmon

## Delivery

A change that affects the running monitor or its API is not done at the
commit. Deploy it in the same turn. Do not wait for a separate deploy
request. A documentation change that does not affect the running program
needs no deploy.

This is local. It is not a push, a pull request, or a release.

1. From this repo, run `make supervise`. That builds the release binary and
   restarts the supervisor program `loadmon`.
2. When the menu-bar app changed, run `make run` as well. That rebuilds
   `.build/Loadmon.app`, quits the running Loadmon, and opens the new one.
3. Confirm `supervisorctl status loadmon` is RUNNING and
   `GET http://127.0.0.1:18746/health` answers. Report the pid and the
   `writer=` field.

Do not replace the installed LaunchDaemon `loadmond`, and do not sudo, unless
the user explicitly asks. The supervised `loadmon-api` is the only writer of
`loadmon.sqlite`; `writer=` is always `user`. Report the `installed=` and
`rows=` fields too: `installed` is when the running binary was installed, and
`rows` is what the last minute fold wrote.

## Design

`docs/design.md` is the plan this repo is executing, phase by phase, as the
targets under 🎯T2. Read its section 2 before working on any of them. Develop
against a second daemon with `--data-dir` and another `--addr` port, never
against the live data directory.

## Gates

profile: base

override:
  - pr-workflow: skip
