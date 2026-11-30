.PHONY: run app icon test lint format tla

CONFIG ?= debug
APP := .build/$(CONFIG)/Heosx.app
# Homebrew passes --disable-sandbox: SwiftPM cannot sandbox inside its sandbox.
SWIFTFLAGS ?=

# The app, run from its bundle so Info.plist (Local Network, ATS) applies.
# Logs go to this terminal.
run: app
	$(APP)/Contents/MacOS/Heosx

app:
	swift build -c $(CONFIG) $(SWIFTFLAGS)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp .build/$(CONFIG)/Heosx $(APP)/Contents/MacOS/Heosx
	cp Info.plist $(APP)/Contents/Info.plist
	cp Icon/AppIcon.icns $(APP)/Contents/Resources/AppIcon.icns
	codesign --force --sign - $(APP)

# After changing Icon/icon.swift: the app's icon and the website's, both committed.
icon:
	mkdir -p .build/AppIcon.iconset
	swift Icon/icon.swift .build/icon.png
	for size in 16 32 128 256 512; do \
		sips -z $$size $$size .build/icon.png --out .build/AppIcon.iconset/icon_$${size}x$${size}.png; \
		sips -z $$((size * 2)) $$((size * 2)) .build/icon.png --out .build/AppIcon.iconset/icon_$${size}x$${size}@2x.png; \
	done >/dev/null
	iconutil -c icns .build/AppIcon.iconset -o Icon/AppIcon.icns
	sips -z 180 180 .build/icon.png --out site/public/icon.png >/dev/null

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

# The app's state machines, modelled in tla/ and checked by tla-checker
# (tla-rs, in Rust), built once into .build with cargo. Each spec's .cfg says
# what is checked.
TLA := .build/tla-rs/bin/tla
TLA_VERSION := 0.24.11

tla: $(TLA)
	@for spec in tla/*.tla; do \
		echo "== $$spec"; \
		out=$$($(TLA) $$spec --config $${spec%.tla}.cfg --check-liveness 2>&1); \
		status=$$?; \
		echo "$$out" | grep -E 'violated|No errors found|Reachable states'; \
		[ $$status -eq 0 ] || exit 1; \
	done

$(TLA):
	cargo install --root .build/tla-rs tla-checker --version $(TLA_VERSION) --locked
