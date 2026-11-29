TT ?= tt

.PHONY: deps lint test test-integration clean

deps:
	$(TT) rocks remove dlm 2>/dev/null || true
	$(TT) rocks make
	$(TT) rocks install luatest 1.4.5
	$(TT) rocks install luacheck 0.26.0
	$(TT) rocks install expirationd 1.7.0

lint:
	./.rocks/bin/luacheck .

test:
	./.rocks/bin/luatest -v test/unit

# Integration instances are booted from checkouts under ./tmp.
test-integration:
	./.rocks/bin/luatest -v test/integration

clean:
	rm -rf .rocks tmp
