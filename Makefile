# mac appとdaemonの署名に使う自己署名identity（作成はscripts/create-local-signing-identity.sh）。
# ad-hocへ落とさないのは、ビルドごとにcdhashが変わってTCC（マイク / システム音声）の許可が毎回外れるため。
# Apple Developmentの証明書も使わない。失効済みのものでは、SMAppServiceの登録がbackgroundtaskmanagementdに拒否される。
MAC_SIGN_IDENTITY ?= Notetake Local Signing
DERIVED := .build/DerivedData
# シミュレーター向けはgeneric iOS向けとplatformが違うので、DerivedDataを分ける
DERIVED_SIM := .build/DerivedDataSim
IOS_SIM := platform=iOS Simulator,name=iPhone 17e
APP_BUNDLE := $(DERIVED)/Build/Products/Debug/Notetake.app
INSTALL_APP ?= /Applications/Notetake.app
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
APP_BUNDLE_ID := io.github.bash0c7.notetake
LOGS := .build/logs
# compiler diagnostics with a file position; tool-level notices (e.g. AppIntents metadata) do not match
DIAG := '\.swift:[0-9]+:[0-9]+: (warning|error):'
# xcodebuild's own scheme-level failures (missing platform runtime, provisioning, etc.) are not
# compiler diagnostics and can occur even when xcodebuild's own exit code is unreliable (issue #10)
XCODEBUILD_ERROR := '^xcodebuild: error:'

SHELL := /bin/bash
.SHELLFLAGS := -eo pipefail -c
export PATH := /usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin

.PHONY: test daemon project app install-app register-login-item verify clean

test:
	swift test

daemon:
	@security find-identity -v -p codesigning | grep -F '"$(MAC_SIGN_IDENTITY)"' >/dev/null || { \
	  echo "error: 署名identity「$(MAC_SIGN_IDENTITY)」がkeychainに無い。scripts/create-local-signing-identity.shを実行する" >&2; exit 1; }
	swift build -c release --product notetaked \
	  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Sources/notetaked/Info.plist
	codesign --force --sign "$(MAC_SIGN_IDENTITY)" --identifier io.github.bash0c7.notetaked .build/release/notetaked

project:
	cd Apps && xcodegen generate

app: daemon project
	xcodebuild -project Apps/Notetake.xcodeproj -scheme Notetake -configuration Debug -derivedDataPath $(DERIVED) -allowProvisioningUpdates build

install-app: app
	ditto --rsrc --extattr --acl "$(APP_BUNDLE)" "$(INSTALL_APP)"
	$(LSREGISTER) -f "$(INSTALL_APP)"
	./.claude/skills/mac-app/scripts/launch.sh /tmp/notetake-app.log
	@echo "installed: $(INSTALL_APP)"

# SMAppService registers when the freshly installed app launches. Verify that
# Background Task Management accepted it for login launch before returning.
register-login-item: install-app
	@entry="$$(sfltool dumpbtm | awk -v bundle="$(APP_BUNDLE_ID)" '/^ #/ { if (found) exit; entry = $$0 "\\n"; next } { entry = entry $$0 "\\n" } $$0 ~ "Bundle Identifier: " bundle "$$" { found = 1 } END { if (!found) exit 1; printf "%s", entry }')"; \
	printf '%s\n' "$$entry" | grep -F 'Disposition: [enabled, allowed' >/dev/null; \
	echo "login item: $(APP_BUNDLE_ID) enabled and allowed"

# The single verification gate: every target compiles warning-free, all tests pass,
# the mac app builds, the iOS app (with the embedded watch app) compiles without signing,
# and NotetakeEngine's and NotetakeCore's tests pass on the iOS simulator.
verify:
	mkdir -p $(LOGS)
	swift build 2>&1 | tee $(LOGS)/verify-build.log; test $${PIPESTATUS[0]} -eq 0
	! grep -E $(DIAG) $(LOGS)/verify-build.log
	swift test 2>&1 | tee $(LOGS)/verify-test.log; test $${PIPESTATUS[0]} -eq 0
	$(MAKE) app 2>&1 | tee $(LOGS)/verify-app.log; test $${PIPESTATUS[0]} -eq 0
	! grep -E $(DIAG) $(LOGS)/verify-app.log
	! grep -E $(XCODEBUILD_ERROR) $(LOGS)/verify-app.log
	xcodebuild -project Apps/Notetake.xcodeproj -scheme NotetakeMobile -destination 'generic/platform=iOS' \
	  -derivedDataPath $(DERIVED) CODE_SIGNING_ALLOWED=NO build 2>&1 | tee $(LOGS)/verify-ios.log; test $${PIPESTATUS[0]} -eq 0
	! grep -E $(DIAG) $(LOGS)/verify-ios.log
	! grep -E $(XCODEBUILD_ERROR) $(LOGS)/verify-ios.log
	xcodebuild test -project Apps/Notetake.xcodeproj -scheme NotetakeEngineTests -destination '$(IOS_SIM)' \
	  -derivedDataPath $(DERIVED_SIM) CODE_SIGNING_ALLOWED=NO 2>&1 | tee $(LOGS)/verify-ios-sim-test.log; test $${PIPESTATUS[0]} -eq 0
	! grep -E $(DIAG) $(LOGS)/verify-ios-sim-test.log
	! grep -E $(XCODEBUILD_ERROR) $(LOGS)/verify-ios-sim-test.log
	xcodebuild test -project Apps/Notetake.xcodeproj -scheme NotetakeCoreTests -destination '$(IOS_SIM)' \
	  -derivedDataPath $(DERIVED_SIM) CODE_SIGNING_ALLOWED=NO 2>&1 | tee $(LOGS)/verify-ios-sim-core-test.log; test $${PIPESTATUS[0]} -eq 0
	! grep -E $(DIAG) $(LOGS)/verify-ios-sim-core-test.log
	! grep -E $(XCODEBUILD_ERROR) $(LOGS)/verify-ios-sim-core-test.log
	xcodebuild -project Apps/Notetake.xcodeproj -scheme NotetakeMobile -destination '$(IOS_SIM)' \
	  -derivedDataPath $(DERIVED_SIM) CODE_SIGNING_ALLOWED=NO build 2>&1 | tee $(LOGS)/verify-ios-sim.log; test $${PIPESTATUS[0]} -eq 0
	! grep -E $(DIAG) $(LOGS)/verify-ios-sim.log
	! grep -E $(XCODEBUILD_ERROR) $(LOGS)/verify-ios-sim.log
	@echo "verify: OK"

clean:
	rm -rf .build Apps/Notetake.xcodeproj
