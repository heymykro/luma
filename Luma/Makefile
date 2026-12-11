# Assembles Luma.app from the SPM build.
#   make app       local build -> build/Luma.app (stripped, locally signed)
#   make release   verified anonymous ad-hoc release artifacts
#   make clean
APP     := build/Luma.app
BINARY  := .build/release/Luma
VERSION   := $(shell /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
RELEASE_STAGE := build/release-stage
RELEASE_OUT   := build/release-out
RELEASE_PREVIOUS := build/release-previous
# Luma releases are intentionally anonymous: ad-hoc signing seals the bundle
# for integrity without attaching a developer or team identity. Hardened
# runtime protections do not require either identity or notarization.
SIGN_IDENTITY   ?= -
SWIFT_FLAGS     ?= -Xswiftc -Osize

.PHONY: app release clean

app:
	@xcrun --find actool >/dev/null 2>&1 || \
		{ echo "make app needs the full Xcode 26 app for actool: sudo xcode-select -s /Applications/Xcode.app" >&2; exit 1; }
	swift build -c release $(SWIFT_FLAGS)
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp $(BINARY) $(APP)/Contents/MacOS/Luma
	strip -S -x $(APP)/Contents/MacOS/Luma
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	# The Liquid Glass icon, compiled the way Xcode does: macOS 26 draws it live in
	# every icon style; older macOS uses the flat copies and Luma.icns it also writes.
	# Absolute paths: actool hands the work to a long-lived helper that resolves
	# relative paths against its own folder, which can be another checkout's.
	# It reports problems on stdout and still exits 0, so check what it wrote.
	xcrun actool $(CURDIR)/Resources/Luma.icon --compile $(CURDIR)/$(APP)/Contents/Resources \
		--output-partial-info-plist $(CURDIR)/build/icon-info.plist --app-icon Luma \
		--target-device mac --platform macosx --minimum-deployment-target 13.0 \
		--optimization space --errors --warnings >/dev/null
	@test -f $(APP)/Contents/Resources/Assets.car -a -f $(APP)/Contents/Resources/Luma.icns || \
		{ echo "actool wrote no icon into $(APP)" >&2; exit 1; }
	cp ../LICENSE $(APP)/Contents/Resources/LICENSE.txt
	printf 'APPL????' > $(APP)/Contents/PkgInfo
	codesign --force --sign "$(SIGN_IDENTITY)" --options runtime $(APP)
	@du -sh $(APP)
	@echo "designated requirement: $$(codesign -d --requirements - $(APP) 2>&1 | tail -1)"

# Anonymous releases still fail closed on bundle integrity, architecture,
# archive integrity, disk-image integrity, and published checksums.
release:
	@test "$(VERSION)" != "0.2.0-beta.2" || \
		{ echo "bump Info.plist: 0.2.0-beta.2 is the already-published legacy beta" >&2; exit 1; }
	@test "$(SIGN_IDENTITY)" = "-" || \
		{ echo "release policy requires anonymous ad-hoc signing (SIGN_IDENTITY=-)" >&2; exit 1; }
	@if [ ! -e "$(RELEASE_OUT)" ] && [ -e "$(RELEASE_PREVIOUS)" ]; then \
		mv "$(RELEASE_PREVIOUS)" "$(RELEASE_OUT)"; \
	fi
	@rm -rf $(RELEASE_STAGE) $(RELEASE_PREVIOUS)
	@mkdir -p $(RELEASE_STAGE)
	@$(MAKE) app SIGN_IDENTITY=-
	@test "$$(lipo -archs $(APP)/Contents/MacOS/Luma)" = "arm64" || \
		{ echo "release binary must contain only arm64" >&2; exit 1; }
	@codesign --verify --deep --strict --verbose=2 $(APP)
	@codesign -d --verbose=4 $(APP) 2>&1 | grep -q '^Signature=adhoc$$' || \
		{ echo "release app is not ad-hoc signed" >&2; exit 1; }
	@codesign -d --verbose=4 $(APP) 2>&1 | grep -q '^TeamIdentifier=not set$$' || \
		{ echo "anonymous release unexpectedly has a team identity" >&2; exit 1; }
	@codesign -d --verbose=4 $(APP) 2>&1 | grep -q 'flags=.*runtime' || \
		{ echo "release app is missing hardened runtime" >&2; exit 1; }
	@codesign -d --requirements - $(APP) 2>&1 | grep -q 'designated => cdhash' || \
		{ echo "anonymous release must use its cdhash designated requirement" >&2; exit 1; }
	@test -f $(APP)/Contents/Resources/Assets.car -a -f $(APP)/Contents/Resources/Luma.icns || \
		{ echo "release app is missing its compiled icon" >&2; exit 1; }
	@test -z "$$(codesign -d --entitlements - $(APP) 2>/dev/null)" || \
		{ echo "release app must carry no entitlements" >&2; exit 1; }
	@ditto -c -k --norsrc --keepParent $(APP) $(RELEASE_STAGE)/Luma-$(VERSION).zip
	@unzip -tq $(RELEASE_STAGE)/Luma-$(VERSION).zip >/dev/null
	@if unzip -Z1 $(RELEASE_STAGE)/Luma-$(VERSION).zip | grep -Eq '(^|/)\._|^__MACOSX/'; then \
		echo "release ZIP contains AppleDouble metadata" >&2; exit 1; \
	fi
	@set -e; T=$$(mktemp -d); trap 'rm -rf "$$T"' EXIT; \
		ditto -x -k $(RELEASE_STAGE)/Luma-$(VERSION).zip "$$T"; \
		codesign --verify --deep --strict --verbose=2 "$$T/Luma.app"; \
		test "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$$T/Luma.app/Contents/Info.plist")" = "$(VERSION)"; \
		rm -rf "$$T"; trap - EXIT
	@cp $(RELEASE_STAGE)/Luma-$(VERSION).zip $(RELEASE_STAGE)/Luma.zip
	@cmp -s $(RELEASE_STAGE)/Luma-$(VERSION).zip $(RELEASE_STAGE)/Luma.zip
	@scripts/dmg.sh $(RELEASE_STAGE)/Luma-$(VERSION).dmg
	@hdiutil verify $(RELEASE_STAGE)/Luma-$(VERSION).dmg >/dev/null
	@cp $(RELEASE_STAGE)/Luma-$(VERSION).dmg $(RELEASE_STAGE)/Luma.dmg
	@cmp -s $(RELEASE_STAGE)/Luma-$(VERSION).dmg $(RELEASE_STAGE)/Luma.dmg
	@cd $(RELEASE_STAGE) && shasum -a 256 Luma-$(VERSION).dmg Luma.dmg \
		Luma-$(VERSION).zip Luma.zip | tee Luma-$(VERSION).sha256
	@cd $(RELEASE_STAGE) && shasum -a 256 -c Luma-$(VERSION).sha256
	@printf 'Luma v%s anonymous release artifacts verified\n' '$(VERSION)' > $(RELEASE_STAGE)/READY
	@set -e; \
		if [ -e "$(RELEASE_OUT)" ]; then mv "$(RELEASE_OUT)" "$(RELEASE_PREVIOUS)"; fi; \
		trap 'if [ ! -e "$(RELEASE_OUT)" ] && [ -e "$(RELEASE_PREVIOUS)" ]; then mv "$(RELEASE_PREVIOUS)" "$(RELEASE_OUT)"; fi' EXIT HUP INT TERM; \
		mv "$(RELEASE_STAGE)" "$(RELEASE_OUT)"; \
		trap - EXIT HUP INT TERM; \
		rm -rf "$(RELEASE_PREVIOUS)"
	@echo "release: verified artifacts promoted to $(RELEASE_OUT) — v$(VERSION)"

clean:
	rm -rf .build build
