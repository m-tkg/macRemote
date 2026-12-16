.PHONY: gen build test probe

PROJECT := MacRemote.xcodeproj
LOCAL_CONFIG := Config/Local.xcconfig
LOCAL_TEAM := $(shell if [ -f $(LOCAL_CONFIG) ]; then awk -F= '/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=/ {value=$$2; sub(/;.*/, "", value); sub(/[[:space:]]*\/\/.*/, "", value); gsub(/[[:space:]]/, "", value); print value; exit}' $(LOCAL_CONFIG); fi)
XCODEGEN ?= $(shell command -v xcodegen || echo /opt/homebrew/bin/xcodegen)

ifeq ($(strip $(LOCAL_TEAM)),)
SIGNING_SETTINGS := CODE_SIGN_IDENTITY=-
else
SIGNING_SETTINGS := DEVELOPMENT_TEAM=$(LOCAL_TEAM) 'CODE_SIGN_IDENTITY=Apple Development'
endif

gen:
	$(XCODEGEN) generate

build: gen
	xcodebuild -project $(PROJECT) -scheme MacRemote -configuration Debug build $(SIGNING_SETTINGS)

test: gen
	xcodebuild -project $(PROJECT) -scheme MacRemoteCoreTests test $(SIGNING_SETTINGS)

probe: gen
	xcodebuild -project $(PROJECT) -scheme mrprobe build $(SIGNING_SETTINGS)
