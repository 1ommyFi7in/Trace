SHELL := /bin/bash
.DEFAULT_GOAL := help
PROFILE ?= dev
ENGINE ?= codex
TASK ?= next
COUNT ?= 1
export PROFILE ENGINE TASK COUNT MODEL FILE OUT
.PHONY: help doctor check db-up db-stop db-status backup restore rollback test-db test-go test-swift test build dev release run clean status prompt verify agent
help:
	@echo 'make doctor | check | status | prompt | agent | verify | db-up | db-stop | db-status | backup | restore | rollback | test-db | test-go | test-swift | test | build | dev | release | run | clean'
doctor:
	bash scripts/doctor.sh
check:
	python3 scripts/check.py
	python3 tests/test_archive.py
	python3 tests/test_meeting_import.py
	python3 tests/test_obsidian_import.py
	python3 tests/test_obsidian_vault.py
	python3 tests/test_runner.py
	python3 tests/test_acceptance_core.py
db-up db-stop db-status:
	python3 scripts/db.py $(@:db-%=%) --profile "$$PROFILE"
backup:
	@if [[ -n "$$OUT" ]]; then python3 scripts/db.py backup --profile "$$PROFILE" --out "$$OUT"; else python3 scripts/db.py backup --profile "$$PROFILE"; fi
restore:
	@test -n "$$FILE" || { echo 'Укажи FILE=/путь/к/снимку.tracebackup'; exit 2; }
	python3 scripts/db.py restore --profile "$$PROFILE" --file "$$FILE"
rollback:
	python3 scripts/db.py rollback --profile "$$PROFILE"
test-db:
	python3 tests/roundtrip.py
test-go:
	cd backend && go vet ./... && go test -race -count=1 ./...
test-swift:
	xcrun swift test --package-path macos
test: check test-db test-go test-swift
build:
	bash scripts/build.sh debug
release:
	bash scripts/build.sh release
dev: build
	python3 scripts/db.py up --profile dev
	open "build/debug/Trace Dev.app"
run: release
	python3 scripts/db.py up --profile prod
	open "build/release/Trace.app"
clean:
	rm -rf ./build ./macos/.build
status prompt verify agent:
	@python3 scripts/agent.py $@
