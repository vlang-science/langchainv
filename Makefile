V ?= v
VMODULES_PARENT := $(abspath $(CURDIR)/..)

.PHONY: help test test-prod fmt fmt-verify check-md audit-docs danger-test bench

help:
	@echo "LangChainV targets:"
	@echo "  make test         Run sequential package tests and examples"
	@echo "  make test-prod    Run sequential tests and examples with -prod"
	@echo "  make fmt-verify   Verify V formatting from VMODULES parent"
	@echo "  make check-md     Check Markdown formatting and README examples"
	@echo "  make audit-docs   Verify 100% public V doc comment coverage"
	@echo "  make danger-test  Run DangerJS unit tests"
	@echo "  make bench        Run single-core -prod AI slice benchmark"

test:
	cd "$(VMODULES_PARENT)" && ./langchainv/bin/test

test-prod:
	cd "$(VMODULES_PARENT)" && ./langchainv/bin/test --prod

fmt:
	cd "$(VMODULES_PARENT)" && VJOBS=1 $(V) -no-parallel -cc gcc fmt -w ./langchainv

fmt-verify:
	cd "$(VMODULES_PARENT)" && VJOBS=1 $(V) -no-parallel -cc gcc fmt -verify ./langchainv

check-md:
	cd "$(VMODULES_PARENT)" && VJOBS=1 $(V) -no-parallel -cc gcc check-md -hide-warnings -skip-line-length-check ./langchainv

audit-docs:
	v run scripts/audit_public_docs.vsh --root . --summary

danger-test:
	node --test .github/danger/dangerfile.test.mjs

bench:
	cd "$(VMODULES_PARENT)" && VJOBS=1 $(V) -no-parallel -cc gcc -prod -cflags -fno-lto -o /tmp/lc_ai_bench ./langchainv/benchmarks/ai_slice_bench.v && taskset -c 0 /tmp/lc_ai_bench && rm -f /tmp/lc_ai_bench
