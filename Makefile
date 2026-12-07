PYTHON ?= python3
APP    := build/SFW Mode.app

.DEFAULT_GOAL := help

.PHONY: help
help: ## Show this help
	@awk 'BEGIN {FS = ":.*?## "} \
		/^##@ / {printf "  \033[1m%s\033[0m\n", substr($$0, 5); next} \
		/^[a-zA-Z0-9_\/.-]+:.*?## / {printf "  \033[1m%-14s\033[0m %s\n", $$1, $$2}' \
		$(MAKEFILE_LIST)

##@ Install

.PHONY: install
install: ## Build and install the app and its daemon (asks for an administrator password)
	./install.sh

.PHONY: uninstall
uninstall: ## Remove the app, daemon and resolver files; backs up the policy first
	./uninstall.sh

##@ Build

.PHONY: build/app
build/app: ## Compile and ad-hoc sign the app into ./build without installing
	@mkdir -p "$(APP)/Contents/MacOS"
	cp Sources/Info.plist "$(APP)/Contents/Info.plist"
	xcrun swiftc -swift-version 5 -target "$$(uname -m)-apple-macosx13.0" -parse-as-library -O \
		Sources/SFWMode.swift -o "$(APP)/Contents/MacOS/SFWMode"
	codesign --force --sign - "$(APP)"

.PHONY: build/clean
build/clean: ## Remove build artefacts
	rm -rf ./build

##@ Test

.PHONY: test/all
test/all: ## Run the backend unit tests (override the interpreter with PYTHON=...)
	$(PYTHON) -m unittest discover -s tests -v

##@ Lint

.PHONY: lint
lint: ## Check shell syntax and the Info.plist
	bash -n install.sh uninstall.sh
	plutil -lint Sources/Info.plist
