.PHONY: gen build test probe release install deploy zip

PROJECT := MacRemote.xcodeproj
LOCAL_CONFIG := Config/Local.xcconfig
LOCAL_TEAM := $(shell if [ -f $(LOCAL_CONFIG) ]; then awk -F= '/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=/ {value=$$2; sub(/;.*/, "", value); sub(/[[:space:]]*\/\/.*/, "", value); gsub(/[[:space:]]/, "", value); print value; exit}' $(LOCAL_CONFIG); fi)
XCODEGEN ?= $(shell command -v xcodegen || echo /opt/homebrew/bin/xcodegen)
SECONDARY_FROM_CONFIG := $(shell if [ -f $(LOCAL_CONFIG) ]; then awk -F= '/^[[:space:]]*MR_SECONDARY_HOST[[:space:]]*=/ {value=$$2; sub(/;.*/, "", value); sub(/[[:space:]]*\/\/.*/, "", value); gsub(/^[[:space:]]+|[[:space:]]+$$/, "", value); print value; exit}' $(LOCAL_CONFIG); fi)
SECONDARY ?= $(SECONDARY_FROM_CONFIG)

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

release: gen
	xcodebuild -project $(PROJECT) -scheme MacRemote -configuration Release -derivedDataPath build/DerivedData build $(SIGNING_SETTINGS)
	mkdir -p build/Release
	rm -rf build/Release/MacRemote.app
	ditto build/DerivedData/Build/Products/Release/MacRemote.app build/Release/MacRemote.app

install:
	@if pgrep -x MacRemote >/dev/null; then echo 'MacRemote is running. Quit it, then run make install again.'; exit 1; fi
	$(MAKE) release
	rm -rf /Applications/MacRemote.app
	ditto build/Release/MacRemote.app /Applications/MacRemote.app

deploy:
	@if [ -z "$(SECONDARY)" ]; then echo 'Set MR_SECONDARY_HOST in Config/Local.xcconfig or pass SECONDARY=user@host to make deploy.'; exit 1; fi
	$(MAKE) release
	ssh "$(SECONDARY)" 'mkdir -p /Applications/MacRemote.app'
	rsync -a --delete build/Release/MacRemote.app/ "$(SECONDARY):/Applications/MacRemote.app/"

zip: release
	ditto -c -k --keepParent build/Release/MacRemote.app build/MacRemote.zip
