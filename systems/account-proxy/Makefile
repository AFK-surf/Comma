OUT ?= ../apps/salix_agent/priv/subscription_worker
TESTBIN ?= ../apps/salix_agent/priv/subscription_worker_test
SOURCES := $(shell find . -path './.upstream' -prune -o -name '*.go' -print)
DEPS := $(SOURCES) go.mod go.sum patches/embedded-sdk.patch .upstream/go.mod

# Each build writes a temporary file and renames it, so concurrent builds
# never leave a truncated binary.
$(OUT): $(DEPS)
	mkdir -p $(dir $(OUT))
	CGO_ENABLED=0 go build -trimpath -o $(OUT).tmp.$$$$ ./cmd/salix-account-proxy && mv -f $(OUT).tmp.$$$$ $(OUT)

# Test binary whose TestWorkerProcess runs the worker against a test
# upstream; never in the release image.
testbin: $(TESTBIN)

$(TESTBIN): $(DEPS)
	mkdir -p $(dir $(TESTBIN))
	CGO_ENABLED=0 go test -c -trimpath -o $(TESTBIN).tmp.$$$$ . && mv -f $(TESTBIN).tmp.$$$$ $(TESTBIN)

.upstream/go.mod:
	./bootstrap.sh

.PHONY: testbin
