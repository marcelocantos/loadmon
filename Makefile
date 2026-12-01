.PHONY: build test journey app run supervise release-dist

build:
	swift build -c release

test:
	swift test

journey:
	swift build
	LOADMON_JOURNEY=1 swift test --filter LoadmonJourneyTests

app: build
	bin=$$(swift build -c release --show-bin-path); \
	rm -rf .build/Loadmon.app; \
	mkdir -p .build/Loadmon.app/Contents/MacOS; \
	cp "$$bin/Loadmon" .build/Loadmon.app/Contents/MacOS/Loadmon; \
	cp "$$bin/loadmond" .build/Loadmon.app/Contents/MacOS/loadmond; \
	cp Info.plist .build/Loadmon.app/Contents/Info.plist; \
	scripts/sign.sh com.marcelocantos.loadmond .build/Loadmon.app/Contents/MacOS/loadmond
	scripts/sign.sh com.marcelocantos.loadmon .build/Loadmon.app

run: app
	-pkill -x Loadmon
	@# LaunchServices refuses to open the app (error -600) while the old one is still exiting.
	@n=0; while pgrep -x Loadmon >/dev/null && [ $$n -lt 50 ]; do sleep 0.1; n=$$((n + 1)); done
	open .build/Loadmon.app || { sleep 1; open .build/Loadmon.app; }

# Build the release API and install/restart the com.marcelocantos.loadmon
# LaunchAgent. The name predates launchd; docs and agents call `make supervise`.
supervise:
	launchd/install.sh

release-dist:
	scripts/release-package.sh "$(VERSION)"
