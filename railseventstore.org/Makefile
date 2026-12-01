SED_OPTS := $(shell sed --version >/dev/null 2>&1 && echo '-i' || echo '-i ""')

install: ## Install dependencies
	@npm install --no-fund --no-audit
.PHONY: install

build: ## Output static files (production)
	@npm run build
.PHONY: build

serve:
	@npm run serve
.PHONY: serve

watch:
	@npx chokidar-cli "docs/**/*.md*" \
		"src/**/*.js" \
		-c "make build" \
		--initial
.PHONY: watch

dev: ## Run server (development)
	@$(MAKE) -j2 watch serve
.PHONY: dev

release: ## Release new docs version (VERSION=x.y.z)
	@cp -r docs versioned_docs/version-$(VERSION)
	@cp sidebars.json versioned_sidebars/version-$(VERSION)-sidebars.json
	@ruby bin/add_version.rb $(VERSION)
	@sed $(SED_OPTS) "s|releases/tag/v[0-9][0-9.]*|releases/tag/v$(VERSION)|g" docusaurus.config.js
.PHONY: release

include ../support/make/help.mk


