.PHONY: build test app run supervise release-dist

build:
	swift build -c release

test:
	swift test

app: build
	bin=$$(swift build -c release --show-bin-path); \
	rm -rf .build/Loadmon.app; \
	mkdir -p .build/Loadmon.app/Contents/MacOS; \
	cp "$$bin/Loadmon" .build/Loadmon.app/Contents/MacOS/Loadmon; \
	cp "$$bin/loadmond" .build/Loadmon.app/Contents/MacOS/loadmond; \
	cp Info.plist .build/Loadmon.app/Contents/Info.plist; \
	codesign --force --sign - .build/Loadmon.app

run: app
	-pkill -x Loadmon
	open .build/Loadmon.app

supervise:
	supervisor/install.sh

release-dist:
	scripts/release-package.sh "$(VERSION)"
