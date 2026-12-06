TT ?= tt
MIN_COVERAGE ?= 90

.PHONY: deps lint test test-integration coverage clean

deps:
	$(TT) rocks remove dlm 2>/dev/null || true
	$(TT) rocks make
	$(TT) rocks install luatest 1.4.5
	$(TT) rocks install luacheck 0.26.0
	$(TT) rocks install expirationd 1.7.0
	$(TT) rocks install luacov 0.13.0

lint:
	./.rocks/bin/luacheck .

test:
	./.rocks/bin/luatest -v test/unit

# Integration instances are booted from checkouts under ./tmp.
test-integration:
	./.rocks/bin/luatest -v test/integration

# Line coverage of the module and the role over both suites, gated at
# MIN_COVERAGE.
coverage:
	MIN_COVERAGE=$(MIN_COVERAGE) ./test/coverage/run.sh

clean:
	rm -rf .rocks .rocks_cov tmp coverage-badge
