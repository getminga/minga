.PHONY: help clean done pre-pr lint lint.full lint.format lint.credo lint.credo.changed lint.compile lint.dialyzer lint.dialyzer.incremental lint.ex-dna lint.reach lint.fix test test.llm \
       native.support native.headless native.mcp native.gtk xcodegen-install xcodegen-generate \
       release release-headless release-mac install install-headless install-mac install-rust-gtk uninstall

.DEFAULT_GOAL := help

help:
	@printf "\n\033[1;35m╭────────────────────────────────────────────╮\033[0m\n"
	@printf "\033[1;35m│\033[0m  \033[1mMinga developer commands\033[0m                 \033[1;35m│\033[0m\n"
	@printf "\033[1;35m╰────────────────────────────────────────────╯\033[0m\n\n"
	@printf "\033[1;36mRun the editor\033[0m\n"
	@printf "  \033[1mbin/minga\033[0m          Launch the native GUI or headless editor commands\n"
	@printf "  \033[1mbin/minga --headless\033[0m Start a headless BEAM daemon\n\n"
	@printf "  \033[1mmake clean\033[0m         Reset this worktree's Minga development profile\n\n"
	@printf "\033[1;36mQuality checks\033[0m\n"
	@printf "  \033[1mmake pre-pr\033[0m        Diff-aware pre-PR gate: spec/code check, changed Elixir/Rust lint, and Storyboard receipt\n"
	@printf "  \033[1mmake done\033[0m          Optional local sweep: lint, non-heavy tests, and applicable site/macOS checks\n"
	@printf "  \033[1mmake lint\033[0m          Local static checks: format, changed Credo, ExDNA, compile, incremental Dialyzer, Reach arch policy\n"
	@printf "  \033[1mmake lint.full\033[0m     Full gate: format, Credo, ExDNA, compile, classic Dialyzer, Reach arch and smells\n"
	@printf "  \033[1mmake lint.fix\033[0m      Run format and strict Credo\n"
	@printf "  \033[1mmake test\033[0m          Build parser support and run the full ExUnit suite\n"
	@printf "  \033[1mmake test.llm\033[0m      Build parser support and run LLM-friendly tests\n\n"
	@printf "\033[1;36mNative builds\033[0m\n"
	@printf "  \033[1mmake native.support\033[0m Build parser and native helper binaries for tests and source runs\n"
	@printf "  \033[1mmake native.headless\033[0m Build native binaries for the standalone headless release\n"
	@printf "  \033[1mmake native.mcp\033[0m     Build the Rust MCP stdio bridge (minga-mcp)\n"
	@printf "  \033[1mmake native.gtk\033[0m     Build and install the Linux GTK4 renderer in priv\n"
	@printf "  \033[1mmake xcodegen-install\033[0m Install the pinned XcodeGen locally\n"
	@printf "  \033[1mmake xcodegen-generate\033[0m Regenerate the macOS Xcode project\n\n"
	@printf "\033[1;36mBuild and install\033[0m\n"
	@printf "  \033[1mmake release\033[0m       Build release artifacts for this platform\n"
	@printf "  \033[1mmake release-headless\033[0m Build the standalone headless release\n"
	@printf "  \033[1mmake release-mac\033[0m   Build the macOS GUI app\n"
	@printf "  \033[1mmake install\033[0m       Install available local artifacts\n"
	@printf "  \033[1mmake install-rust-gtk\033[0m Install the Rust GTK app with its desktop entry and icon (Linux)\n"
	@printf "  \033[1mmake uninstall\033[0m     Remove installed local artifacts\n\n"
	@printf "\033[2mTip: pass a file to a launcher, for example \033[0m\033[1mbin/minga README.md\033[0m\n\n"

clean:
	@python3 scripts/dev_profile.py clean

# ── Platform detection ──────────────────────────────────────────────────
OS       := $(shell uname -s)
ARCH     := $(shell uname -m)

# Normalize the CPU name to match release artifact names.
ifeq ($(ARCH),arm64)
  ARCH := aarch64
endif

ifeq ($(OS),Darwin)
  HEADLESS_TARGET := minga_macos_$(ARCH)
  STANDALONE_INSTALL_NAME := minga-headless
else
  HEADLESS_TARGET := minga_linux_$(ARCH)
  STANDALONE_INSTALL_NAME := minga
endif

# ── Install paths ───────────────────────────────────────────────────────
PREFIX  ?= $(HOME)/.local
BINDIR   = $(PREFIX)/bin
APP_DIR ?= /Applications

HEADLESS_RELEASE := _build/prod/rel/minga
HEADLESS_ARCHIVE := _build/prod/$(HEADLESS_TARGET).tar.gz
HEADLESS_INSTALL_DIR := $(PREFIX)/libexec/minga-headless

# The Rust GTK app is matched to its desktop entry and icon by its app ID (docs/design/linux.md).
RUST_GTK_APP_ID := dev.mingacode.Minga
RUST_GTK_DESKTOP := $(PREFIX)/share/applications/$(RUST_GTK_APP_ID).desktop
RUST_GTK_ICON_DIR := $(PREFIX)/share/icons/hicolor
RUST_GTK_ICON_SOURCE := packaging/linux/$(RUST_GTK_APP_ID)
RUST_GTK_ICON_SIZES := 48 64 128 256 512
RUST_GTK_ICONS := $(RUST_GTK_ICON_DIR)/scalable/apps/$(RUST_GTK_APP_ID).svg $(foreach size,$(RUST_GTK_ICON_SIZES),$(RUST_GTK_ICON_DIR)/$(size)x$(size)/apps/$(RUST_GTK_APP_ID).png)

# ── Lint ────────────────────────────────────────────────────────────────

# Local lint gates. scripts/lint runs independent checks concurrently, replays each log in a fixed order, skips the compile chain on docs-only branches, and keeps Reach smells (advisory-only, exit 0, about 4 minutes) in the full gate only; the Reach arch policy is a 12s gate in both.
pre-pr:
	@scripts/pre_pr_check

done:
	@scripts/lint done

lint:
	@scripts/lint fast

lint.full:
	@scripts/lint full

lint.format:
	mix format --check-formatted

lint.credo:
	mix credo --strict

lint.credo.changed:
	scripts/credo_changed

lint.compile:
	mix compile --warnings-as-errors

lint.dialyzer:
	mix dialyzer

lint.dialyzer.incremental:
	mix dialyzer.incremental

lint.ex-dna:
	mix ex_dna --cache --max-clones 0

lint.reach:
	mix reach.check --arch --smells

lint.fix:
	mix format
	mix credo --strict

# ── Test ────────────────────────────────────────────────────────────────

test: native.support
	mix test

test.llm: native.support
	mix test.llm

# ── Native builds ───────────────────────────────────────────────────────

native.support:
	mix native.build.support

native.headless:
	mix native.build.headless

native.mcp:
	mix native.build.mcp

native.gtk:
	@test "$(OS)" = Linux || { echo "make native.gtk is only available on Linux." >&2; exit 1; }
	@pkg-config --atleast-version=4.14 gtk4 || { \
		echo "Install GTK 4.14+ development packages and pkg-config." >&2; exit 1; \
	}
	cd rust && cargo build --locked --release -p minga-gtk
	install -Dm755 rust/target/release/minga-gtk priv/minga-renderer-gtk

# ── XcodeGen ────────────────────────────────────────────────────────────

XCODEGEN_DIR := $(CURDIR)/.tools/xcodegen
XCODEGEN_BIN := $(XCODEGEN_DIR)/bin/xcodegen

xcodegen-install:
	@scripts/install_xcodegen "$(XCODEGEN_DIR)"

xcodegen-generate: xcodegen-install
	@cd macos && "$(XCODEGEN_BIN)" generate

# ── Release (build without installing) ─────────────────────────────────

ifeq ($(OS),Linux)
release-headless: export EXQLITE_USE_SYSTEM :=
endif

release-headless:
	@echo "Building standalone headless release for $(HEADLESS_TARGET)..."
	MIX_ENV=prod mix deps.get --only prod
	@if [ "$(OS)" = Linux ]; then MIX_ENV=prod mix deps.clean exqlite --build; fi
	MIX_ENV=prod mix native.build.headless
	MIX_ENV=prod mix release.headless --overwrite
	@scripts/check-release-contents "$(HEADLESS_RELEASE)" --runtime-receipt "$$MINGA_RELEASE_ERTS_RECEIPT" \
		--help-inventory-sha256 "$$(cat "$(HEADLESS_RELEASE).help-inventory.sha256")"
	COPYFILE_DISABLE=1 tar -czf "$(HEADLESS_ARCHIVE)" -C "$(dir $(HEADLESS_RELEASE))" "$(notdir $(HEADLESS_RELEASE))"
	@echo "Headless archive: $(HEADLESS_ARCHIVE)"

release-mac:
ifeq ($(OS),Darwin)
release-mac: xcodegen-install
	@command -v xcodebuild >/dev/null 2>&1 || { echo "\033[31mError: xcodebuild not found. Install Xcode from the App Store.\033[0m"; exit 1; }
	@echo "Building macOS GUI app..."
	PATH="$(XCODEGEN_DIR)/bin:$$PATH" MIX_ENV=prod mix app.assemble
	@echo "\033[32mMinga.app built successfully.\033[0m"
else
	@echo "\033[31mError: make release-mac is only available on macOS.\033[0m"; exit 1
endif

release: release-headless
ifeq ($(OS),Darwin)
release: release-mac
endif

# ── Install ─────────────────────────────────────────────────────────────

install-headless: release-headless
	@mkdir -p "$(BINDIR)" "$(HEADLESS_INSTALL_DIR)"
	rsync -a --delete "$(HEADLESS_RELEASE)/" "$(HEADLESS_INSTALL_DIR)/"
	ln -sfn "$$(cd "$(HEADLESS_INSTALL_DIR)" && pwd -P)/launchers/minga" "$(BINDIR)/$(STANDALONE_INSTALL_NAME)"
	@"$(BINDIR)/$(STANDALONE_INSTALL_NAME)" --version

install-mac: release-mac
ifeq ($(OS),Darwin)
	@echo "Installing Minga.app to $(APP_DIR)..."
	@APP_PATH=$$(MIX_ENV=prod mix run --no-start -e ' \
		project_path = Path.join([File.cwd!(), "macos", "Minga.xcodeproj"]); \
		{output, 0} = System.cmd("xcodebuild", [ \
			"-project", project_path, "-scheme", "Minga", \
			"-configuration", "Release", "-showBuildSettings"], stderr_to_stdout: true); \
		[dir] = Regex.run(~r/BUILT_PRODUCTS_DIR = (.+)/, output, capture: :all_but_first); \
		[product] = Regex.run(~r/FULL_PRODUCT_NAME = (.+)/, output, capture: :all_but_first); \
		IO.write(Path.join(String.trim(dir), String.trim(product)))' 2>/dev/null); \
	if [ -z "$$APP_PATH" ] || [ ! -d "$$APP_PATH" ]; then \
		echo "\033[31mError: Could not locate Minga.app after build.\033[0m"; exit 1; \
	fi; \
	rm -rf "$(APP_DIR)/Minga.app" && \
	cp -R "$$APP_PATH" "$(APP_DIR)/Minga.app" || { \
		echo "\033[33mPermission denied. Try: sudo make install-mac\033[0m"; exit 1; \
	}; \
	mkdir -p "$(BINDIR)"; \
	ln -sf "$(APP_DIR)/Minga.app/Contents/Resources/bin/minga" "$(BINDIR)/minga"; \
	ln -sf "$(APP_DIR)/Minga.app/Contents/Resources/bin/minga-headless" "$(BINDIR)/minga-headless"; \
	echo "\033[32mInstalled Minga.app and launchers to $(BINDIR)\033[0m"
else
	@echo "\033[31mError: make install-mac is only available on macOS.\033[0m"; exit 1
endif

# Builds the Rust GTK app and installs it with the desktop entry and icon its app ID names, so the desktop shows Minga's name and icon in its frame and task switcher. The entry's Exec uses the installed launcher's full path, because a desktop session's PATH often lacks $(BINDIR).
install-rust-gtk:
	@test "$(OS)" = Linux || { echo "make install-rust-gtk is only available on Linux." >&2; exit 1; }
	cd rust && cargo build --locked --release -p minga-gtk
	install -Dm755 rust/target/release/minga-gtk "$(BINDIR)/minga-gtk"
	@mkdir -p "$(dir $(RUST_GTK_DESKTOP))"
	sed 's|^Exec=minga |Exec=$(BINDIR)/minga |' packaging/linux/$(RUST_GTK_APP_ID).desktop > "$(RUST_GTK_DESKTOP)"
	install -Dm644 $(RUST_GTK_ICON_SOURCE)/$(RUST_GTK_APP_ID).svg "$(RUST_GTK_ICON_DIR)/scalable/apps/$(RUST_GTK_APP_ID).svg"
	for size in $(RUST_GTK_ICON_SIZES); do install -Dm644 $(RUST_GTK_ICON_SOURCE)/$(RUST_GTK_APP_ID)-$$size.png "$(RUST_GTK_ICON_DIR)/$${size}x$${size}/apps/$(RUST_GTK_APP_ID).png"; done
	-gtk-update-icon-cache -f -t "$(RUST_GTK_ICON_DIR)"

ifeq ($(OS),Darwin)
install: install-mac
else
install: install-headless
endif

# ── Uninstall ───────────────────────────────────────────────────────────

uninstall:
	@rm -f "$(BINDIR)/minga" && echo "Removed $(BINDIR)/minga" || true
	@rm -f "$(BINDIR)/minga-headless" "$(BINDIR)/minga-tui" && echo "Removed $(BINDIR)/minga-headless" || true
	@rm -rf "$(HEADLESS_INSTALL_DIR)"
	@rm -f "$(BINDIR)/minga-gtk" "$(RUST_GTK_DESKTOP)" $(foreach icon,$(RUST_GTK_ICONS),"$(icon)")
ifeq ($(OS),Darwin)
	@rm -rf "$(APP_DIR)/Minga.app" && echo "Removed $(APP_DIR)/Minga.app" || true
endif
	@echo "\033[32mUninstall complete.\033[0m"
