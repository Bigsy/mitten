.DEFAULT_GOAL := build

DERIVED_DATA ?= $(CURDIR)/DerivedData
BETA_DERIVED_DATA ?= $(CURDIR)/DerivedData/BetaSmoke
BETA_PYTHON ?= python3.12
BETA_XCODE_FLAGS ?= -jobs 3 CODE_SIGNING_ALLOWED=NO
INSTALL_APP ?=
APPLICATIONS_DIR ?= /Applications
MITMPROXY_RS ?=
HOST_PROFILE ?= $(or $(wildcard $(HOME)/Library/Developer/Mitten/Profiles/Host.provisionprofile),/Applications/Mitten.app/Contents/embedded.provisionprofile)
EXTENSION_PROFILE ?= $(or $(wildcard $(HOME)/Library/Developer/Mitten/Profiles/Extension.provisionprofile),/Applications/Mitten.app/Contents/Library/SystemExtensions/com.hedworth.Mitten.NetworkExtension.systemextension/Contents/embedded.provisionprofile)
NOTARY_PROFILE ?= Mitten
MITTEN_MITMDUMP ?=
DESTINATION ?= platform=macOS
PREVIEW_ARGS ?= --dark
PYTHON ?= python3
XCODE_FLAGS ?=
# Set to 1 for serial wire checks.
WIRE_TEST_JOBS ?= 6
# Xcode test workers: each runs whole test classes in its own copy of the app.
NATIVE_TEST_JOBS ?= 8

APP = $(DERIVED_DATA)/Build/Products/Debug/Mitten.app
override BUNDLED_MITMDUMP = $(APP)/Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump
BETA_ENGINE = $(BETA_DERIVED_DATA)/Build/Products/Debug/Mitten.app/Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump
XCODE = xcodebuild -project Mitten.xcodeproj -scheme Mitten -configuration Debug -destination '$(DESTINATION)' -derivedDataPath '$(DERIVED_DATA)' $(XCODE_FLAGS)

.PHONY: build test beta-smoke run preview install

build:
	$(XCODE) build

test:
	$(XCODE) build-for-testing
	'$(PYTHON)' -B Tests/run_tests.py --engine '$(BUNDLED_MITMDUMP)' --wire-jobs '$(WIRE_TEST_JOBS)' \
		$(XCODE) -parallel-testing-enabled YES -parallel-testing-worker-count '$(NATIVE_TEST_JOBS)' test-without-building

beta-smoke:
	xcodebuild -project Mitten.xcodeproj -scheme Mitten -configuration Debug -destination '$(DESTINATION)' -derivedDataPath '$(BETA_DERIVED_DATA)' $(BETA_XCODE_FLAGS) build
	'$(BETA_PYTHON)' -B Tests/beta_listener_smoke.py '$(BETA_ENGINE)'

run: build
	open --env 'MITTEN_MITMDUMP=$(MITTEN_MITMDUMP)' '$(APP)'

install:
ifneq ($(strip $(INSTALL_APP)),)
	python3 -B Scripts/install-app.py '$(INSTALL_APP)' '$(APPLICATIONS_DIR)'
else
	python3 -B Scripts/build-and-install.py --derived-data '$(DERIVED_DATA)' --applications '$(APPLICATIONS_DIR)' \
		--upstream '$(MITMPROXY_RS)' --host-profile '$(HOST_PROFILE)' \
		--extension-profile '$(EXTENSION_PROFILE)' --notary-profile '$(NOTARY_PROFILE)'
endif

# AppKit treats an unpaired flag such as --compact as a file to open, and SwiftUI then skips the window.
# Saved window state can also keep the window closed. Previews ignore both.
preview: build
	open -g -n '$(APP)' --args --preview $(PREVIEW_ARGS) -NSTreatUnknownArgumentsAsOpen NO -ApplePersistenceIgnoreState YES

-include Makefile.local
