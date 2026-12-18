.PHONY: gen build test probe release install deploy zip ios ota ota-build

PROJECT := MacRemote.xcodeproj
LOCAL_CONFIG := Config/Local.xcconfig
LOCAL_TEAM := $(shell if [ -f $(LOCAL_CONFIG) ]; then awk -F= '/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=/ {value=$$2; sub(/;.*/, "", value); sub(/[[:space:]]*\/\/.*/, "", value); gsub(/[[:space:]]/, "", value); print value; exit}' $(LOCAL_CONFIG); fi)
XCODEGEN ?= $(shell command -v xcodegen || echo /opt/homebrew/bin/xcodegen)
SECONDARY_FROM_CONFIG := $(shell if [ -f $(LOCAL_CONFIG) ]; then awk -F= '/^[[:space:]]*MR_SECONDARY_HOST[[:space:]]*=/ {value=$$2; sub(/;.*/, "", value); sub(/[[:space:]]*\/\/.*/, "", value); gsub(/^[[:space:]]+|[[:space:]]+$$/, "", value); print value; exit}' $(LOCAL_CONFIG); fi)
SECONDARY ?= $(SECONDARY_FROM_CONFIG)
LOCAL_RELEASE_SIGN_IDENTITY := $(shell if [ -f $(LOCAL_CONFIG) ]; then awk -F= '/^[[:space:]]*MR_RELEASE_SIGN_IDENTITY[[:space:]]*=/ {value=$$2; sub(/;.*/, "", value); sub(/[[:space:]]*\/\/.*/, "", value); gsub(/"/, "", value); gsub(/^[[:space:]]+|[[:space:]]+$$/, "", value); print value; exit}' $(LOCAL_CONFIG); fi)
RELEASE_SIGN_IDENTITY ?= $(if $(strip $(LOCAL_RELEASE_SIGN_IDENTITY)),$(LOCAL_RELEASE_SIGN_IDENTITY),Developer ID Application)
VERSION_SETTINGS :=
ifneq ($(origin MARKETING_VERSION),undefined)
VERSION_SETTINGS += MARKETING_VERSION=$(MARKETING_VERSION)
endif
ifneq ($(origin CURRENT_PROJECT_VERSION),undefined)
VERSION_SETTINGS += CURRENT_PROJECT_VERSION=$(CURRENT_PROJECT_VERSION)
endif

# Debug builds and tests inherit local signing settings; Release is signed by sign_release.sh.
ifeq ($(strip $(LOCAL_TEAM)),)
SIGNING_SETTINGS := CODE_SIGN_IDENTITY=-
else
SIGNING_SETTINGS :=
endif

gen:
	$(XCODEGEN) generate

build: gen
	xcodebuild -project $(PROJECT) -scheme MacRemote -configuration Debug build $(SIGNING_SETTINGS) $(VERSION_SETTINGS)

test: gen
	xcodebuild -project $(PROJECT) -scheme MacRemoteCoreTests test $(SIGNING_SETTINGS) $(VERSION_SETTINGS)

probe: gen
	xcodebuild -project $(PROJECT) -scheme mrprobe build $(SIGNING_SETTINGS) $(VERSION_SETTINGS)

release: gen
	@Scripts/sign_release.sh --check "$(RELEASE_SIGN_IDENTITY)"
	xcodebuild -project $(PROJECT) -scheme MacRemote -configuration Release -derivedDataPath build/DerivedData build CODE_SIGNING_ALLOWED=NO CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO ENABLE_HARDENED_RUNTIME=YES $(VERSION_SETTINGS)
	@Scripts/package_release.sh build/DerivedData/Build/Products/Release/MacRemote.app "$(RELEASE_SIGN_IDENTITY)"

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

ios: gen
	xcodebuild -project $(PROJECT) -scheme MacRemoteMobile -destination 'generic/platform=iOS' -configuration Debug build CODE_SIGNING_ALLOWED=NO $(VERSION_SETTINGS)

# Ad-hoc OTA build of the iPhone/iPad app; see Scripts/ota.sh for the Local.xcconfig settings.
ota:
	Scripts/ota.sh

ota-build:
	Scripts/ota.sh --no-deploy

zip: release
	ditto -c -k --keepParent build/Release/MacRemote.app build/MacRemote.zip
