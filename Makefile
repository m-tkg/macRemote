.PHONY: gen build test probe

PROJECT := MacRemote.xcodeproj
LOCAL_CONFIG := Config/Local.xcconfig
LOCAL_TEAM := $(shell if [ -f $(LOCAL_CONFIG) ]; then awk -F= '/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=/ {value=$$2; sub(/;.*/, "", value); sub(/[[:space:]]*\/\/.*/, "", value); gsub(/[[:space:]]/, "", value); print value; exit}' $(LOCAL_CONFIG); fi)
XCODEGEN ?= $(shell command -v xcodegen || echo /opt/homebrew/bin/xcodegen)

# With Config/Local.xcconfig (DEVELOPMENT_TEAM, CODE_SIGN_STYLE and
# CODE_SIGN_IDENTITY), Base.xcconfig includes it and signing comes from there.
# Without it, build with an ad hoc signature.
ifeq ($(strip $(LOCAL_TEAM)),)
SIGNING_SETTINGS := CODE_SIGN_IDENTITY=-
else
SIGNING_SETTINGS :=
endif

gen:
	$(XCODEGEN) generate

build: gen
	xcodebuild -project $(PROJECT) -scheme MacRemote -configuration Debug build $(SIGNING_SETTINGS)

test: gen
	xcodebuild -project $(PROJECT) -scheme MacRemoteCoreTests test $(SIGNING_SETTINGS)

probe: gen
	xcodebuild -project $(PROJECT) -scheme mrprobe build $(SIGNING_SETTINGS)
