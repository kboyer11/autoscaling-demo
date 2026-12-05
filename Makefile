# Surge: Kubernetes Autoscaling Lab
# Run `make help` for the list of targets.

SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

COMPOSE := docker compose
# Override to smoke-test the cluster: make smoke API=http://localhost:8080
API     ?= http://localhost:8000


.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | \
	  awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

.PHONY: prereqs
prereqs: ## Check that every required tool is installed
	@bash scripts/check-prereqs.sh

# --------------------------------------------------------------- local dev ---

.env:
	@cp .env.example .env
	@echo "Created .env from .env.example"

.PHONY: dev
dev: .env ## Start API + Postgres + Redis locally and wait until ready
	$(COMPOSE) up -d --build api
	@echo -n "Waiting for $(API)/readyz "
	@for i in $$(seq 1 60); do \
	  if curl -fs $(API)/readyz >/dev/null 2>&1; then echo " ready."; exit 0; fi; \
	  echo -n "."; sleep 1; \
	done; echo " timed out"; $(COMPOSE) logs --tail=50 api; exit 1
	@echo "API running at $(API)  (docs: $(API)/docs)"

.PHONY: dev-logs
dev-logs: ## Follow the local API logs
	$(COMPOSE) logs -f api

.PHONY: dev-down
dev-down: ## Stop the local stack (keeps the Postgres volume)
	$(COMPOSE) --profile test down

.PHONY: dev-reset
dev-reset: ## Stop the local stack and delete the Postgres volume
	$(COMPOSE) --profile test down -v

.PHONY: test
test: .env ## Run pytest against real Postgres + Redis in containers
	$(COMPOSE) --profile test run --rm --build tests

.PHONY: smoke
smoke: ## Curl every endpoint of the running local API
	@set -x; \
	curl -fsS -i "$(API)/api/work" ; echo; \
	curl -fsS -i "$(API)/api/items/1" ; echo; \
	curl -fsS -i -X POST "$(API)/api/orders" -H 'content-type: application/json' -d '{"item_id": 1, "quantity": 2}' ; echo; \
	curl -fsS "$(API)/metrics" | grep -E '^http_requests_total'
