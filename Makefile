.DEFAULT_GOAL := help
SHELL := /bin/bash

help: ## Mostra esta ajuda
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

build: ## Compila (debug)
	swift build

release: ## Compila em release
	swift build -c release

app: ## Monta o Super Notes.app
	./scripts/build_app.sh

run: ## Compila e abre o app
	./scripts/run.sh

dmg: app ## Gera o instalador .dmg
	./scripts/package_dmg.sh

universal: ## .app universal (arm64 + x86_64)
	UNIVERSAL=1 ./scripts/build_app.sh

test: ## Roda a bateria de auto-testes embutida
	swift build && ./.build/debug/SuperNotes --self-test

lint: ## Checagem rápida de compilação
	swift build 2>&1 | grep -E "warning:|error:" | sort | uniq -c | sort -rn | head -40 || true

clean: ## Limpa artefatos
	rm -rf .build .dist

.PHONY: help build release app run dmg universal test lint clean
