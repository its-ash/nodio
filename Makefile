.PHONY: run build install deploy clean bump

CONFIG ?= debug
APP = build/Nodio.app
BIN = .build/$(CONFIG)/VoxType
INSTALL_DIR = /Applications
TAP ?= ../homebrew-tap
LLM_URL ?= http://127.0.0.1:9694/v1/chat/completions
LLM_MODEL ?= router/text

run: build
	@echo "→ Launching Nodio…"
	@open "$(APP)"

build:
	@echo "→ Building Nodio ($(CONFIG))…"
	@swift build -c $(CONFIG)
	@mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources" "$(APP)/Contents/Frameworks"
	@cp "$(BIN)" "$(APP)/Contents/MacOS/Nodio"
	@rm -rf "$(APP)/Contents/Frameworks/whisper.framework"
	@ditto .build/$(CONFIG)/whisper.framework "$(APP)/Contents/Frameworks/whisper.framework"
	@cp VoxType/Info.plist "$(APP)/Contents/Info.plist"
	@cp VoxType/AppIcon.icns "$(APP)/Contents/Resources/" 2>/dev/null || true
	@cp VoxType/Resources/mic.svg "$(APP)/Contents/Resources/" 2>/dev/null || true
	@codesign --force --deep --sign - --identifier com.nodio.app \
		--entitlements VoxType/Nodio.entitlements "$(APP)"
	@echo "→ Built $(APP)"

install:
	@$(MAKE) --no-print-directory build CONFIG=release
	@echo "→ Installing to $(INSTALL_DIR)…"
	@pkill -x Nodio 2>/dev/null && sleep 1 || true
	@rm -rf "$(INSTALL_DIR)/Nodio.app"
	@ditto "$(APP)" "$(INSTALL_DIR)/Nodio.app"
	@open "$(INSTALL_DIR)/Nodio.app"
	@echo "→ Installed $(INSTALL_DIR)/Nodio.app"

clean:
	@swift package clean
	@rm -rf build

bump:
	@V="$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' VoxType/Info.plist)"; \
	B="$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' VoxType/Info.plist)"; \
	NEW="$$(echo "$$V" | awk -F. '{printf "%d.%d.%d", $$1, $$2, $$3 + 1}')"; \
	/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $$NEW" -c "Set :CFBundleVersion $$((B + 1))" VoxType/Info.plist; \
	echo "→ Version $$V → $$NEW (build $$((B + 1)))"

deploy:
	VERSION="$(VERSION)" TAP="$(TAP)" LLM_URL="$(LLM_URL)" LLM_MODEL="$(LLM_MODEL)" bash scripts/deploy.sh
