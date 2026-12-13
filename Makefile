PROTO_SRC := ../rivendell-forge-docs/proto

.PHONY: gen-proto build test test-integration build-image

gen-proto:
	podman run --rm --network=host \
		-v "$(CURDIR):/service:Z" \
		-v "$(abspath $(PROTO_SRC)):/proto:ro,Z" \
		-w /service \
		docker.io/bufbuild/buf:latest generate /proto \
		--path /proto/forge/common/v1/envelope.proto \
		--path /proto/forge/materials/v1/service.proto \
		--path /proto/forge/materials/v1/events.proto

build:
	swift build

test:
	swift test

test-integration:
	RUN_INTEGRATION_TESTS=1 swift test --filter Integration

build-image:
	podman build --network=host -t rivendell-forge-materials:local -f Containerfile .
