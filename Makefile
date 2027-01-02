.DEFAULT_GOAL := package

PROJECT := SimpleAUHost.xcodeproj
SCHEME := SimpleAUHost
APP_NAME := SimpleAUHost
CONFIGURATION ?= Release
DESTINATION ?= platform=macOS
DERIVED_DATA := $(CURDIR)/build/DerivedData
DIST_DIR := $(CURDIR)/dist
APP_BUNDLE := $(APP_NAME).app
BUILT_APP := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/$(APP_BUNDLE)
STAGED_APP := $(DIST_DIR)/$(APP_BUNDLE)
PACKAGE := $(DIST_DIR)/$(APP_NAME)-$(CONFIGURATION).zip
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

.PHONY: help build bundle package run test soak loopback lint clean

help:
	@printf "Targets:\n"
	@printf "  make build    Build %s in %s\n" "$(APP_BUNDLE)" "$(DERIVED_DATA)"
	@printf "  make bundle   Copy the built app bundle into %s\n" "$(DIST_DIR)"
	@printf "  make package  Zip the app bundle for transfer to another Mac\n"
	@printf "  make run      Launch the built app\n"
	@printf "  make test     Run the unit tests and the engine verification\n"
	@printf "  make soak     Verify the engine in real time for SOAK_SECONDS (default 20)\n"
	@printf "  make loopback Verify the engine on a real audio device, BlackHole by default\n"
	@printf "  make lint     Run SwiftLint using .swiftlint.yml\n"
	@printf "  make clean    Remove build and dist artifacts\n"

build:
	@mkdir -p "$(DERIVED_DATA)" "$(DIST_DIR)"
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(CONFIGURATION)" \
		-derivedDataPath "$(DERIVED_DATA)" \
		-destination "$(DESTINATION)" \
		build

bundle: build
	@rm -rf "$(STAGED_APP)"
	ditto "$(BUILT_APP)" "$(STAGED_APP)"

package: bundle
	@rm -f "$(PACKAGE)"
	ditto -c -k --sequesterRsrc --keepParent "$(STAGED_APP)" "$(PACKAGE)"
	@printf "Created %s\n" "$(PACKAGE)"

run: build
	@pkill -x "$(APP_NAME)" >/dev/null 2>&1 || true
	@touch "$(BUILT_APP)" "$(BUILT_APP)/Contents/Info.plist"
	@"$(LSREGISTER)" -f "$(BUILT_APP)" >/dev/null 2>&1 || true
	open -n "$(BUILT_APP)"

TEST_COMMAND = xcodebuild test \
	-project "$(PROJECT)" \
	-scheme "$(SCHEME)" \
	-destination "$(DESTINATION)" \
	-derivedDataPath "$(CURDIR)/build/TestDerivedData"
SOAK_SECONDS ?= 20
LOOPBACK_DEVICE ?= BlackHole
LOOPBACK_CLICKS ?= 5

test:
	$(TEST_COMMAND)

# Release code, because timing is the point. TEST_RUNNER_ hands a variable to the tests.
soak:
	TEST_RUNNER_SAH_SOAK_SECONDS="$(SOAK_SECONDS)" $(TEST_COMMAND) \
		-configuration Release ENABLE_TESTABILITY=YES -only-testing:SimpleAUHostTests/EngineSoakTests

loopback:
	TEST_RUNNER_SAH_LOOPBACK_DEVICE="$(LOOPBACK_DEVICE)" TEST_RUNNER_SAH_LOOPBACK_CLICKS="$(LOOPBACK_CLICKS)" $(TEST_COMMAND) \
		-only-testing:SimpleAUHostTests/HardwareLoopbackTests

lint:
	@command -v swiftlint >/dev/null 2>&1 || { \
		printf "swiftlint not found. Install SwiftLint to use make lint.\n" >&2; \
		exit 127; \
	}
	swiftlint --config .swiftlint.yml

clean:
	rm -rf "$(CURDIR)/build" "$(DIST_DIR)"
