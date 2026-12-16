.PHONY: build test journey app run supervise release-dist release-tap

build:
	swift build -c release

# The default gate runs every test, the daemon journeys included. A journey that is skipped
# is not a pass, so the gate sets LOADMON_JOURNEY itself; a bare `swift test` still skips them.
test:
	swift build
	cp "$$(swift build --show-bin-path)/loadmon-api" .build/gate-loadmon-api
	scripts/sign-runtime.sh .build/gate-loadmon-api --sign - --identifier com.marcelocantos.loadmon-api
	scripts/check-runtime.sh .build/gate-loadmon-api
	scripts/test-runtime.sh
	swift test --skip LoadmonJourneyTests
	$(MAKE) journey

# Journeys run one at a time: each starts its own daemon and burners, and eighteen at once on a
# loaded host starve one another rather than test the product (🎯T2.11).
journey:
	swift build
	LOADMON_JOURNEY=1 swift test --filter LoadmonJourneyTests --no-parallel

app: build
	set -e; \
	bin=$$(swift build -c release --show-bin-path); \
	mkdir -p .build/Loadmon.app/Contents/MacOS .build/Loadmon.app/Contents/Library/LaunchDaemons; \
	cp "$$bin/Loadmon" .build/Loadmon.app/Contents/MacOS/.Loadmon.tmp; \
	mv -f .build/Loadmon.app/Contents/MacOS/.Loadmon.tmp .build/Loadmon.app/Contents/MacOS/Loadmon; \
	cp "$$bin/loadmond" .build/Loadmon.app/Contents/MacOS/.loadmond.tmp; \
	scripts/sign.sh com.marcelocantos.loadmond .build/Loadmon.app/Contents/MacOS/.loadmond.tmp; \
	mv -f .build/Loadmon.app/Contents/MacOS/.loadmond.tmp .build/Loadmon.app/Contents/MacOS/loadmond; \
	cp -f Info.plist .build/Loadmon.app/Contents/Info.plist; \
	mkdir -p .build/Loadmon.app/Contents/Resources; \
	cp LICENSE NOTICE .build/Loadmon.app/Contents/Resources/; \
	cp -f launchd/com.marcelocantos.loadmon.probe.plist .build/Loadmon.app/Contents/Library/LaunchDaemons/com.marcelocantos.loadmon.probe.plist; \
	scripts/sign.sh com.marcelocantos.loadmon .build/Loadmon.app

run: app
	@# Quit only the instance from this checkout and wait for LaunchServices to let it reopen.
	@set -e; app="$$(pwd -P)/.build/Loadmon.app/Contents/MacOS/Loadmon"; \
	for pid in $$(ps -ax -o pid=,comm= | awk -v app="$$app" '{pid=$$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if ($$0 == app) print pid}'); do \
		[ "$$(ps -p "$$pid" -o comm=)" = "$$app" ] || continue; \
		kill -TERM "$$pid"; \
		n=0; while kill -0 "$$pid" 2>/dev/null && [ $$n -lt 50 ]; do sleep 0.1; n=$$((n + 1)); done; \
	done
	open .build/Loadmon.app || { sleep 1; open .build/Loadmon.app; }

# Build the release API and install/restart the com.marcelocantos.loadmon
# LaunchAgent. The name predates launchd; docs and agents call `make supervise`.
supervise:
	launchd/install.sh

release-dist:
	scripts/release-package.sh "$(VERSION)"

# Tapper writes the tap and attaches checksum.txt to the Loadmon release.
# Use a GitHub login that can write to both repositories.
release-tap:
	@token=$$(gh auth token) && TAPPER_GITHUB_TOKEN="$$token" tapper push --version "$(VERSION)"
