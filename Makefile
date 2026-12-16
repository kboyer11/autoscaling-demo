# Surge: Kubernetes Autoscaling Lab
# Run `make help` for the list of targets.

SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

COMPOSE := docker compose
# Host ports, overridable if something else already uses them:
#   make dev API_PORT=9000      make up HOST_PORT=9080      make grafana GRAFANA_PORT=3001
API_PORT     ?= 8000
HOST_PORT    ?= 8080
GRAFANA_PORT ?= 3000
PROM_PORT    ?= 9090
export API_PORT HOST_PORT GRAFANA_PORT PROM_PORT
# Override to smoke-test the cluster: make smoke API=http://localhost:$(HOST_PORT)
API       ?= http://localhost:$(API_PORT)

# Lint and scan tools run as containers pinned by tag and digest (also in docs/versions.md),
# so local runs and CI use identical versions and nothing needs installing.
SHELLCHECK_IMAGE := koalaman/shellcheck:v0.12.0@sha256:58f379f5dc85dd049c9795f66706745f7cf9c8638f5149f4a5b87c0d42de4149
HADOLINT_IMAGE   := hadolint/hadolint:v2.15.1@sha256:32dac94127fd60b7b7e3fbfc65e1383b9b5e25c9bfd7b8536de7a539fe68a12d
TRIVY_IMAGE      := aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36
ACTIONLINT_IMAGE := rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667

# Pinned chart versions (also recorded in docs/versions.md)
TRAEFIK_CHART_VERSION        := 43.1.0
METRICS_SERVER_CHART_VERSION := 3.14.0
KPS_CHART_VERSION            := 94.5.0
KEDA_CHART_VERSION           := 2.21.1

CLUSTER_NAME := surge
OVERLAY      ?= exp1-baseline
# Load profile for experiments (loadtest/profiles/): make exp1 PROFILE=smoke
PROFILE      ?= standard
# Git short SHA, plus -dirty-<time> if there are uncommitted changes. Evaluated once per make run.
IMAGE_TAG    := $(shell bash -c 'source scripts/lib.sh && image_tag')
IMAGE        := surge-api:$(IMAGE_TAG)
PGBOUNCER_IMAGE := surge-pgbouncer:$(IMAGE_TAG)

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

# ------------------------------------------------------------ quality gates ---

.PHONY: lint
lint: .env ## Ruff lint + format check, shellcheck, hadolint, actionlint
	$(COMPOSE) --profile test build tests
	$(COMPOSE) --profile test run --rm --no-deps tests sh -c 'ruff check --no-cache . && ruff format --no-cache --check .'
	docker run --rm -v "$(CURDIR):/mnt:ro" -w /mnt $(SHELLCHECK_IMAGE) -x scripts/*.sh
	docker run --rm -i $(HADOLINT_IMAGE) < app/Dockerfile
	docker run --rm -i $(HADOLINT_IMAGE) < pgbouncer/Dockerfile
	docker run --rm -v "$(CURDIR):/repo:ro" -w /repo $(ACTIONLINT_IMAGE) -no-color

.PHONY: format
format: .env ## Apply Ruff fixes and formatting to app/ (writes files)
	$(COMPOSE) --profile test build tests
	$(COMPOSE) --profile test run --rm --no-deps --user "$$(id -u):$$(id -g)" -v "$(CURDIR)/app:/app" tests \
	  sh -c 'ruff check --no-cache --fix . && ruff format --no-cache .'

.PHONY: scan
scan: ## Scan the runtime image for fixable HIGH/CRITICAL vulnerabilities
	docker build --target runtime -t surge-api:scan app
	mkdir -p .build
	docker save surge-api:scan -o .build/surge-api-scan.tar
	@# Scanning a tarball means Trivy never needs access to the Docker socket.
	docker run --rm -v "$(CURDIR)/.build:/scan:ro" -v surge-trivy-cache:/root/.cache $(TRIVY_IMAGE) \
	  image --input /scan/surge-api-scan.tar --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 --no-progress
	rm -f .build/surge-api-scan.tar

# -------------------------------------------------------------- kubernetes ---

.PHONY: cluster-up
cluster-up: ## Create the kind cluster and install Traefik (idempotent)
	TRAEFIK_CHART_VERSION=$(TRAEFIK_CHART_VERSION) bash scripts/cluster-up.sh

.PHONY: cluster-down
cluster-down: ## Delete the kind cluster named surge (nothing else)
	kind delete cluster --name $(CLUSTER_NAME)

.PHONY: monitoring
monitoring: .env ## Install metrics-server, Prometheus, Grafana and the dashboard (idempotent)
	METRICS_SERVER_CHART_VERSION=$(METRICS_SERVER_CHART_VERSION) KPS_CHART_VERSION=$(KPS_CHART_VERSION) \
	  bash scripts/monitoring-up.sh

.PHONY: keda
keda: ## Install KEDA, which Experiment 4 scales with (idempotent)
	KEDA_CHART_VERSION=$(KEDA_CHART_VERSION) bash scripts/keda-up.sh

.PHONY: grafana
grafana: ## Open Grafana on localhost:GRAFANA_PORT (default 3000) until Ctrl-C
	bash scripts/grafana.sh

.PHONY: build
build: ## Build the API and PgBouncer images tagged with the git SHA and load them into kind
	docker build --target runtime -t $(IMAGE) app
	docker build -t $(PGBOUNCER_IMAGE) pgbouncer
	kind load docker-image $(IMAGE) $(PGBOUNCER_IMAGE) --name $(CLUSTER_NAME)

.PHONY: deploy
deploy: .env build ## Build, load and deploy OVERLAY (default exp1-baseline)
	bash scripts/deploy.sh $(OVERLAY) $(IMAGE_TAG)

.PHONY: up
up: cluster-up monitoring keda deploy ## Create the cluster, install monitoring and KEDA, and deploy

.PHONY: exp1
exp1: .env build ## Experiment 1: one fixed pod under the PROFILE load (default standard, ~8 min)
	bash scripts/run-experiment.sh exp1-baseline $(PROFILE) $(IMAGE_TAG)

.PHONY: exp2
exp2: .env build ## Experiment 2: HPA on CPU, 1-10 pods (~15 min incl. scale-down wait)
	bash scripts/run-experiment.sh exp2-hpa-cpu $(PROFILE) $(IMAGE_TAG)

.PHONY: exp3
exp3: .env build ## Experiment 3: exp2 with a 40% target and faster probes (compare on PROFILE=spike)
	bash scripts/run-experiment.sh exp3-hpa-tuned $(PROFILE) $(IMAGE_TAG)

.PHONY: exp3-min2
exp3-min2: .env build ## Experiment 3 with minReplicas 2 (cost vs latency; compare on PROFILE=spike)
	bash scripts/run-experiment.sh exp3-min2 $(PROFILE) $(IMAGE_TAG)

.PHONY: exp4
exp4: .env keda build ## Experiment 4: exp3 scaled by KEDA on requests/sec instead of CPU
	bash scripts/run-experiment.sh exp4-keda-rps $(PROFILE) $(IMAGE_TAG)

.PHONY: exp5
exp5: .env build ## Experiment 5: exp3 with a random API pod deleted every 20s during the load
	CHAOS=1 bash scripts/run-experiment.sh exp5-chaos $(PROFILE) $(IMAGE_TAG)

.PHONY: exp6-bottleneck
exp6-bottleneck: .env build ## Experiment 6, part 1: exp3 with Postgres limited to 50 connections
	bash scripts/run-experiment.sh exp6-db-bottleneck $(PROFILE) $(IMAGE_TAG)

.PHONY: exp6
exp6: .env build ## Experiment 6, part 2: the same 50-connection Postgres behind PgBouncer
	bash scripts/run-experiment.sh exp6-pgbouncer $(PROFILE) $(IMAGE_TAG)

.PHONY: status
status: ## Show pods, services, ingress and HPAs in the surge namespace, plus pod CPU/memory
	kubectl --context kind-$(CLUSTER_NAME) -n surge get pods,svc,ingress,hpa -o wide
	@kubectl --context kind-$(CLUSTER_NAME) -n surge get scaledobjects 2>/dev/null || true
	@kubectl --context kind-$(CLUSTER_NAME) -n surge top pods 2>/dev/null || echo "(pod CPU/memory: run make monitoring for metrics-server)"
