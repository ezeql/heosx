.PHONY: run app test lint format

CONFIG ?= debug
APP := .build/$(CONFIG)/Heox.app
# Homebrew passes --disable-sandbox: SwiftPM cannot sandbox inside its sandbox.
SWIFTFLAGS ?=

# The app, run from its bundle so Info.plist (Local Network, ATS) applies.
# Logs go to this terminal.
run: app
	$(APP)/Contents/MacOS/Heox

app:
	swift build -c $(CONFIG) $(SWIFTFLAGS)
	mkdir -p $(APP)/Contents/MacOS
	cp .build/$(CONFIG)/Heox $(APP)/Contents/MacOS/Heox
	cp Info.plist $(APP)/Contents/Info.plist
	codesign --force --sign - $(APP)

# The end-to-end test launches the bundle, so it is built first.
test: app
	swift test

SWIFTLINT := ghcr.io/realm/swiftlint:0.65.1

# swift-format (ships with Xcode) for layout, SwiftLint in Docker for the rest.
lint:
	swift format lint --strict -r Sources Tests Package.swift
	docker run --rm -v "$(CURDIR)":/work:ro -w /work $(SWIFTLINT) lint --strict --quiet

format:
	swift format -i -r Sources Tests Package.swift
