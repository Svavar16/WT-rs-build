SHELL := /bin/bash

# Pull IMAGE_*, HTTP_PORT etc. from .env so every target uses the same values.
-include .env

# podman where it's installed (the build machine), docker otherwise (the
# server). Override with DOCKER=... / DOCKER_COMPOSE=... if both are present.
ifndef DOCKER
DOCKER := $(shell command -v podman >/dev/null 2>&1 && echo podman || echo docker)
endif
DOCKER_COMPOSE ?= $(DOCKER) compose
BACKUP_DIR     ?= backups

# Where image tars are dropped on the server; `make release` picks the newest.
IMAGES_DIR ?= images
# Seconds `make release` waits for the new app to become healthy.
HEALTH_TIMEOUT ?= 60

# ---- Build machine ----
APP_DIR    ?= ../weight-tracker-rs
IMAGE_NAME ?= localhost/weight-tracker
PLATFORM   ?= linux/amd64
# Images are tagged with the app repo's commit; uncommitted changes add -dirty
# so a build can always be traced back to exact source.
BUILD_TAG  ?= $(shell git -C $(APP_DIR) rev-parse --short=12 HEAD 2>/dev/null)$(if $(shell git -C $(APP_DIR) status --porcelain 2>/dev/null),-dirty)
BUILD_IMAGE := $(IMAGE_NAME):$(BUILD_TAG)
IMAGE_FILE  := dist/$(notdir $(IMAGE_NAME))-$(BUILD_TAG).tar.gz

# Deploy target: `make deploy SERVER=user@host` or export SERVER once.
SERVER        ?=
REMOTE_DIR    ?= weight-tracker
# What `sync` copies to the server. .env is never copied - it lives on the server.
DEPLOY_FILES  := docker-compose.yml Makefile .env.example .gitignore README.md nginx

# The cloudflared service only starts when a tunnel token is configured.
COMPOSE := $(DOCKER_COMPOSE) -f docker-compose.yml $(if $(TUNNEL_TOKEN),--profile tunnel)

.PHONY: help env check-env check-server check-tag \
	build image-save upload sync deploy \
	release up down restart logs logs-app logs-nginx logs-tunnel ps nginx-reload \
	db-backup db-restore config pull clean

help: ## Show this help
	@awk 'BEGIN {FS = ":.*## "} /^##@/ {printf "\n%s\n", substr($$0, 5)} /^[a-zA-Z_-]+:.*## / {printf "  %-14s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

check-env:
	@[ -f .env ] || { echo "Missing .env - run 'make env' first" >&2; exit 1; }

check-tag:
	@[ -n "$(BUILD_TAG)" ] || { echo "Could not read a git commit from $(APP_DIR)" >&2; exit 1; }

check-server:
	@[ -n "$(SERVER)" ] || { echo "Set SERVER, e.g. make $(MAKECMDGOALS) SERVER=user@host" >&2; exit 1; }

##@ Build machine

# The app's Dockerfile builds the Angular client too and embeds it in the
# binary, so this machine doesn't need Node or Rust installed.
build: check-tag ## Build the app image, tagged with the app's git commit
	$(DOCKER) build --platform $(PLATFORM) -f $(APP_DIR)/Dockerfile -t $(BUILD_IMAGE) $(APP_DIR)
	@echo "Built $(BUILD_IMAGE)"

# podman is told to write docker-archive explicitly (its default, unless
# containers.conf says otherwise) since the server loads it with docker.
image-save: check-tag ## Save the app image to a tar in dist/
	@mkdir -p dist
	$(DOCKER) save $(if $(filter podman,$(DOCKER)),--format docker-archive) $(BUILD_IMAGE) | gzip > $(IMAGE_FILE)
	@ls -lh $(IMAGE_FILE)

upload: check-server check-tag ## Copy the image tar to the server's images/ folder (run image-save first)
	@[ -f $(IMAGE_FILE) ] || { echo "$(IMAGE_FILE) not found - run make image-save first" >&2; exit 1; }
	ssh $(SERVER) 'mkdir -p $(REMOTE_DIR)/$(IMAGES_DIR)'
	scp $(IMAGE_FILE) $(SERVER):$(REMOTE_DIR)/$(IMAGES_DIR)/

sync: check-server ## Copy the compose and Makefile files to the server
	tar czf - $(DEPLOY_FILES) | ssh $(SERVER) 'mkdir -p $(REMOTE_DIR) && tar xzf - -C $(REMOTE_DIR)'

deploy: check-server build image-save upload sync ## Build, upload and sync, then run make release on the server
	ssh $(SERVER) 'cd $(REMOTE_DIR) && make release FILE=$(IMAGES_DIR)/$(notdir $(IMAGE_FILE))'

##@ Server

env: ## Create .env from .env.example (then edit VAPID_SUBJECT)
	@if [ -f .env ]; then echo ".env already exists - not overwriting" >&2; exit 1; fi
	@cp .env.example .env
	@chmod 600 .env
	@echo "Created .env - set VAPID_SUBJECT (and TUNNEL_TOKEN / GEMINI_API_KEY if you use them)."

release: check-env ## Load the newest tar in images/ (or FILE=...), restart on it, remove old images
	@set -e; \
	file="$(FILE)"; \
	[ -n "$$file" ] || file=$$(ls -1t $(IMAGES_DIR)/*.tar.gz 2>/dev/null | head -1); \
	[ -n "$$file" ] || { echo "No image tar in $(IMAGES_DIR)/ - upload one or pass FILE=..." >&2; exit 1; }; \
	echo "==> Loading $$file"; \
	image=$$(gunzip -c "$$file" | $(DOCKER) load | sed -n 's/^Loaded image[^:]*: *//p' | tail -1); \
	[ -n "$$image" ] || { echo "Could not tell which image $$file contained" >&2; exit 1; }; \
	echo "==> Switching to $$image"; \
	sed -i "s|^IMAGE_TAG=.*|IMAGE_TAG=$${image##*:}|" .env; \
	grep -q '^IMAGE_TAG=' .env || echo "IMAGE_TAG=$${image##*:}" >> .env; \
	$(COMPOSE) up -d --force-recreate --no-deps app; \
	echo "==> Waiting up to $(HEALTH_TIMEOUT)s for the app to answer"; \
	for i in $$(seq 1 $(HEALTH_TIMEOUT)); do \
		$(COMPOSE) exec -T app wget -q -O /dev/null http://127.0.0.1:5171/api/v1/health >/dev/null 2>&1 && break; \
		if [ "$$i" -eq $(HEALTH_TIMEOUT) ]; then \
			echo "App did not become healthy. Check: make logs-app. To roll back: make release FILE=$(IMAGES_DIR)/<older>.tar.gz" >&2; exit 1; \
		fi; \
		sleep 1; \
	done; \
	$(COMPOSE) up -d nginx; \
	echo "==> Reloading nginx (re-resolves the new app container)"; \
	$(COMPOSE) exec -T nginx nginx -s reload; \
	echo "==> Removing old images"; \
	for old in $$($(DOCKER) images --format '{{.Repository}}:{{.Tag}}' $(IMAGE_NAME) | grep -vxF "$$image"); do \
		$(DOCKER) rmi "$$old" || true; \
	done; \
	find $(IMAGES_DIR) -maxdepth 1 -name '*.tar.gz' ! -samefile "$$file" -delete 2>/dev/null || true; \
	echo "==> Released $$image"

up: check-env ## Start the whole stack in the background
	$(COMPOSE) up -d

down: ## Stop and remove the containers (keeps the database volume)
	$(COMPOSE) down

restart: ## Restart all services
	$(COMPOSE) restart

logs: ## Tail logs of all services
	$(COMPOSE) logs -f

logs-app: ## Tail the app logs
	$(COMPOSE) logs -f app

logs-nginx: ## Tail the nginx logs
	$(COMPOSE) logs -f nginx

nginx-reload: ## Validate and reload the nginx config without downtime (after editing nginx/)
	$(COMPOSE) exec nginx nginx -t
	$(COMPOSE) exec nginx nginx -s reload

logs-tunnel: ## Tail the cloudflared logs
	$(COMPOSE) logs -f cloudflared

ps: ## Show service status
	$(COMPOSE) ps

# The app is stopped while the volume is archived, so the SQLite file (and its
# WAL) is in a consistent state. The archive is written by a throwaway run of
# the app image, which can read the volume.
db-backup: check-env ## Archive the data volume to backups/ (stops the app for a moment)
	@mkdir -p $(BACKUP_DIR)
	@out=$(BACKUP_DIR)/weight-data-$$(date +%Y%m%d-%H%M%S).tar.gz; \
	$(COMPOSE) stop app >/dev/null; \
	rc=0; $(COMPOSE) run --rm -T --no-deps --entrypoint tar app -czf - -C /data . > "$$out" || rc=$$?; \
	$(COMPOSE) start app >/dev/null; \
	if [ $$rc -ne 0 ]; then rm -f "$$out"; echo "Backup failed" >&2; exit $$rc; fi; \
	ls -lh "$$out"

# Replaces the current database with the archive. Stops the app while it runs.
db-restore: check-env ## Restore an archive: make db-restore FILE=backups/<archive>.tar.gz (overwrites the database)
	@[ -n "$(FILE)" ] || { echo "Usage: make db-restore FILE=backups/<archive>.tar.gz" >&2; exit 1; }
	$(COMPOSE) stop app
	$(COMPOSE) run --rm -T --no-deps --entrypoint sh --volume "$(abspath $(FILE))":/restore.tar.gz:ro,Z app \
		-c 'rm -rf /data/* && tar xzf /restore.tar.gz -C /data'
	$(COMPOSE) up -d app

config: ## Print the resolved compose config
	$(COMPOSE) config

pull: ## Pull the latest cloudflared image
	$(COMPOSE) pull cloudflared

clean: ## Stop everything AND delete the database volume (destructive)
	@read -p "This deletes all weight data. Continue? [y/N] " ans && [ "$$ans" = y ]
	$(COMPOSE) down -v
