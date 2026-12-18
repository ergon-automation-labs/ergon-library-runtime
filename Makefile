.PHONY: test-handlers test-stores test-nats test-integration test-full help install compile test lint format check docs clean setup-hooks health-check-all push-and-publish release publish-release

SCRIPTS_DIRECTORY ?= $(abspath $(CURDIR)/../scripts)



##@ Targets
install: setup-hooks ## Install dependencies (npm + mix + install git hooks)
	$(MIX) deps.get

_compile-impl:
	$(MIX) compile

test: ## Run all tests
	$(MIX) test

test-handlers:
	MIX_ENV=test $(MIX) test --only handlers --trace

test-stores:
	MIX_ENV=test $(MIX) test --only stores --trace

test-nats:
	MIX_ENV=test $(MIX) test --only nats --trace

test-integration:
	$(MIX) test --include integration --trace

test-full:
	$(MIX) test --include integration --include nats_live --trace

test-watch: ## Run tests in watch mode
	$(MIX) test.watch

lint: ## Run Credo linter
	$(MIX) credo --only warning

format: ## Format code with Elixir formatter
	$(MIX) format

format-check: ## Check code formatting
	$(MIX) format --check-formatted

dialyze: ## Run Dialyzer type checker
	$(MIX) dialyzer

check: compile lint test ## Run all checks (compile + lint + test)

docs: ## Generate documentation
	$(MIX) docs

clean: ## Clean build artifacts
	$(MIX) clean
	rm -rf _build

db-setup: ## Create and migrate test database
	$(MIX) ecto.create
	$(MIX) ecto.migrate

db-drop: ## Drop test database
	$(MIX) ecto.drop

# Bot names for health checks
BOTS := gtd job_applications llm fitness chore terrain learning advocacy sre claude_bridge calendar notification_router context_broker synapse job_scheduler

# Query all bot health endpoints via NATS dev server
health-check: ## Query all bot health endpoints (NATS dev port 4223)
	@echo "Bot Army Health Check (NATS dev port 4223)"
	@echo "============================================="
	@for bot in $(BOTS); do \
		status=$$(nats request --server nats://localhost:4223 bot.$$bot.health '{}' --timeout 3s 2>/dev/null); \
		if echo "$$status" | grep -q '"status"'; then \
			health=$$(echo "$$status" | grep -o '"status":"[^"]*"' | head -1 | cut -d'"' -f4); \
			version=$$(echo "$$status" | grep -o '"version":"[^"]*"' | head -1 | cut -d'"' -f4); \
			printf "  %-22s  %-10s  %s\n" "$$bot" "$$health" "v$$version"; \
		else \
			printf "  %-22s  %-10s  %s\n" "$$bot" "OFFLINE" "-"; \
		fi; \
	done

# Shared targets (push, credo, pre-push-cleanup, bump-version, git-push).
# Defined once in bot_army_infra so they cannot drift per repo.
BOT_ARMY_COMMON_MK := $(abspath $(CURDIR)/../bot_army_infra/make/common.mk)
ifeq ($(wildcard $(BOT_ARMY_COMMON_MK)),)
$(warning bot_army_infra not found at $(BOT_ARMY_COMMON_MK) - shared targets unavailable)
else
include $(BOT_ARMY_COMMON_MK)
endif
HELP_TITLE := Bot Army Runtime development tasks
HELP_NOTE_FILE := help-notes.txt

# Override release targets for libraries to prevent accidental misuse
release:
	@echo "⚠️  Libraries do not have standalone OTP releases. Use 'make push' to update the library."

publish-release:
	@echo "⚠️  Libraries do not have GitHub releases. They are versioned dependencies. Use 'make push' to update."

deploy-bot:
	@echo "⚠️  Libraries are not deployed via Salt. They are compiled into bots. To apply library changes, redeploy the dependent bots."

# Keep push-and-publish as a legacy alias but redirect to push
push-and-publish: push
