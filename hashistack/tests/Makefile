# HashiStack Regression Test Suite — Makefile

.PHONY: test test-all test-plain test-tls test-idempotent test-dirty \
        test-vagrant clean healthcheck help

test: test-all

test-all:
	@bash run_tests.sh

test-plain:
	@bash run_tests.sh 00_plain_deploy

test-tls:
	@bash run_tests.sh 01_tls_deploy

test-idempotent:
	@bash run_tests.sh 02_idempotent_rerun

test-dirty:
	@bash run_tests.sh 03_dirty_state_recovery

test-vagrant:
	@bash run_tests.sh "" vagrant

test-vagrant-%:
	@bash run_tests.sh "$*" vagrant

test-ssh:
	@bash run_tests.sh "" ssh

healthcheck:
	@bash -c '\
		source lib/framework.sh && \
		source lib/remote.sh && \
		source lib/consul_checks.sh && \
		source config/defaults.sh && \
		source config/env.part1_plain && \
		printf "Checking Consul leader... " && \
		leader=$$(http_get "server" "http://127.0.0.1:8500/v1/status/leader" "X-Consul-Token: D1A1A4BD-AAA9-4178-B517-5A5664DD7292" 2>/dev/null || echo "") && \
		if [ -n "$$leader" ] && [ "$$leader" != "\"\"" ]; then \
			printf "OK (leader=%s)\n" "$$leader"; \
		else \
			printf "FAIL\n"; \
		fi'

clean:
	@rm -rf reports/*
	@echo "Reports cleaned"

help:
	@echo "HashiStack Regression Test Suite"
	@echo ""
	@echo "  make test-all        Run all test suites"
	@echo "  make test-plain      Fresh plain Consul deployment"
	@echo "  make test-tls        Fresh TLS Consul deployment"
	@echo "  make test-idempotent Re-run without state corruption"
	@echo "  make test-dirty      Recover from dirty/corrupt state"
	@echo "  make test-vagrant    Run all via Vagrant SSH"
	@echo "  make healthcheck     Quick Consul health check"
	@echo "  make clean           Remove report files"
