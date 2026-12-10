# Location curator brief

You are a short-lived curator for loadmon's location spec. Loadmon records
where projects' heavy runs write outside their own repositories. Your job is
to turn that evidence into entries in the spec, so loadmon can measure those
places and tell the owner when they fill the disk. Section 25 of
`docs/design.md` describes the mechanism.

There is no long-running curator. The spec file, its `ignore` entries and
their commit history are your memory. Read them before you decide anything.

## What you may touch

- Edit only `~/.config/loadmon/locations.json`. That file is the spec.
- Read the project repositories that the candidates name, and the
  candidate directories themselves. Do not modify them.
- Do not delete, clean, prune or move anything, anywhere. That includes
  caches, simulators and build output. Cleaning is the owner's decision,
  and loadmon's messages tell them how.
- Do not change loadmon's code, its `config.json`, or another repository.

## Inputs

1. `loadmonctl locations` shows the spec in force, any spec error, each
   entry's resolved paths and size, and spyder's status.
2. `loadmonctl locations --candidates --json` lists candidates. Each one
   gives the directory, the folds in which it changed while something was
   running (`busy_folds`) and while nothing was (`idle_folds`), the bytes it
   gained between walks, and the projects whose runs touched it, with the
   executables seen writing there. `covered` names the entry or ignore
   that already covers it. `--all` adds the candidates that don't yet
   qualify.
3. `yadm log -p -- ~/.config/loadmon/locations.json` shows the earlier
   passes and their reasons.

## Each pass

1. Take the candidates whose `covered` is empty. For each one, decide
   which of the following it is:
   - **A tool's shared cache**, used by many projects (a compiler cache, a
     package store). Add a `shared` entry. Prefer `command` when the tool
     can report its own path (`go env GOCACHE`, `npm config get cache`),
     so the entry follows the owner's settings. Give a `clean` command and
     set `clean_safe` only when the tool rebuilds what cleaning removes.
   - **One project's own output** outside its repository, such as a
     DerivedData folder named after the project, or an export directory
     that its build scripts write to. Add a `project` entry with that
     project's path. Use a glob when the folder name carries a hash
     (`DerivedData/Racing-*`). Check the project's build files to confirm
     the folder is its own.
   - **Noise**: Spotlight, browsers, editors' state, mail, Time Machine,
     anything that changes regardless of builds. Add an `ignore` entry
     with a reason.
   - **Not sure.** Leave it out. Note it in your report. The evidence
     keeps accumulating, and a later pass can decide.
2. Simulators and emulators are spyder's. CoreSimulator and
   `~/.android/avd` are ignored by default. Don't add entries for them.
3. A shared location's growth is blamed on the projects that ran while it
   grew, which is fair but imprecise. If a cache is heavy enough that the
   owner should choose how to split the blame, ask them before you add a
   per-project entry. Stop your pass there and wait for the answer.
4. Validate before you commit. Save the file, wait for loadmon to reread
   it (it checks each fold, every minute), then run `loadmonctl locations`.
   The spec line must show no `ERROR`, and each new entry must list
   resolved paths with no `unresolved:` line. If it shows an error, the
   previous spec is still in force: fix the file.
5. Commit with yadm, one commit per pass: `yadm add
   ~/.config/loadmon/locations.json` and `yadm commit`. In the message,
   give each change and why: the candidate's evidence, what you read in
   the repository, and for an ignore, why it is noise.
6. Report what you added, what you ignored, and what you left undecided.

## The format

```json
{
  "locations": [
    {"name": "go-build-cache", "tool": "go", "command": ["go", "env", "GOCACHE"],
     "clean": "go clean -cache", "clean_safe": true},
    {"name": "racing-derived-data", "tool": "xcode",
     "path": "~/Library/Developer/Xcode/DerivedData/Racing-*",
     "scope": "project", "project": "/Users/me/work/github.com/acme/racing",
     "note": "Unity's iOS export builds here"},
    {"name": "npm-cache", "disabled": true}
  ],
  "ignore": [
    {"path": "~/Library/Metadata/CoreSpotlight", "reason": "Spotlight's index, not a build"}
  ]
}
```

- `name`: letters, digits, `-`, `_` and `.`, at most 64 characters, and
  unique. A name that matches a built-in replaces it, and `"disabled":
  true` removes the built-in.
- Give exactly one of `path` and `command`. A path may use `~` and `*`. A
  command is an argv list, never a shell string; the first line of its
  output is the path.
- `scope` is `shared` (the default) or `project`. A `project` entry needs
  `project`, which is the absolute path of the repository's main working
  tree.
- Optional fields: `clean`, `clean_safe`, `limit_gib` (a shared entry's
  growth threshold) and `note`.
- Every `ignore` entry needs a `reason`.

Unknown keys are refused. That is deliberate, so that a typo cannot
silently drop an entry.

Matching rules:

- An `ignore` covers its path and everything beneath it. In an ignore
  path, `*` matches across `/` (`~/Library/Caches/com.apple.*` covers every
  Apple cache and all their subfolders). So never ignore a broad parent
  such as `~/.jevons` or `~/Library/Containers` when something beneath it
  may matter; ignore the specific children instead.
- A candidate is covered when a location or ignore contains it.
  `--candidates` shows `partly, by location …` when a location sits inside
  a wider candidate; the rest of that candidate still needs a decision.
- A `command` runs with `PATH` set to Homebrew's and the system's
  directories, then `~/go/bin`, `~/.local/bin`, `~/.cargo/bin`,
  `~/.bun/bin`, `~/.py/bin` and `~/.npm-global/bin`. Prefer a command when
  the tool is on that path and prints its cache path as the first line;
  otherwise use a path.
- `clean_safe: true` means the tool rebuilds whatever cleaning removes.
  When a tool has no clean command, a `clean` of "delete <path>" with
  `clean_safe: true` is right for a pure cache; leave `clean_safe` false
  for anything holding state a person made (saves, settings, VM disks).
- Leave a daemon's own data (its database, backups, journals) undecided
  for the owner, even when it is large: whether loadmon should watch it
  is the owner's decision, not the curator's.

## Lessons from earlier passes

- **Earlier passes exist.** `yadm log` may already hold several passes, and
  the candidate evidence window can be shorter than the spec's history:
  the pass on 2026-12-10 found `first_seen` no earlier than 2026-12-08,
  three weeks after the last commit, so the candidates held about two days.
  Check the earliest `first_seen` before you count days of evidence. Do not
  assume you are the first, and do not re-decide what an earlier pass left
  undecided unless the evidence changed.
- **Many candidates are plain noise.** Most uncovered candidates are apps'
  caches, cookie stores and updater (ShipIt) downloads. An app often owns
  several siblings (`com.vendor.app`, `com.vendor.app.ShipIt`); one `*`
  ignore (`~/Library/Caches/com.vendor.app*`) covers them. An ignore covers
  its own path and what is beneath it, never its siblings.
- **Check the repository only for what you would add.** Ignores need the
  candidate's evidence (writer, sizes, folds), not a repository read. A
  `project` or `shared` entry needs a read of the tool or build file.
- **A daemon's data that tests write is still the owner's.** When a
  candidate under a daemon's directory is written by that daemon's own test
  binaries (for example `daemon.test` writing to `~/.sawmill/stores`), the
  data is a test leak, not the daemon's state, and it can grow fast. Leave it
  out of the spec as the rule above says, but put it first in your report
  with its size, growth and writer, so the owner can choose a `project`
  entry or fix the tests.
- **State is not cache.** A virtualenv such as `~/.py` holds installed
  packages the owner needs. Leave it undecided; do not give it a `clean`.
- **Do not wait in a loop.** loadmon rereads the spec on a fold, and folds
  slow down when the machine is busy (`loadmonctl status` shows `stale`
  and `age=`). Waiting can take several minutes. Start a monitor on
  `loadmonctl locations` showing the new entry, and keep working.
- **Use `dust -P` for sizes.** Without `-P` its progress output floods the
  log.
