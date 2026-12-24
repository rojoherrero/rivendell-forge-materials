PROTO_SRC := ../rivendell-forge-docs/proto
BADGE_SCRIPT := ../rivendell-forge-docs/scripts/update-coverage-badge.sh
SWIFT_IMAGE := docker.io/library/swift:6.3-noble
COV_IGNORE_REGEX := (\.build(-coverage)?/|Tests/|/Gen/)
TEST_INFRA := ../rivendell-forge-docs/infra/run-with-test-infra.sh
TEST_DATABASE_URL ?= postgres://materials_user:materials_dev_pass@127.0.0.1:5433/rivendell_forge?sslmode=disable
TEST_NATS_URL ?= nats://127.0.0.1:4223

.PHONY: gen-proto build test test-integration coverage build-image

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
	RUN_INTEGRATION_TESTS=1 DATABASE_URL="$(TEST_DATABASE_URL)" NATS_URL="$(TEST_NATS_URL)" $(TEST_INFRA) swift test --filter Integration

coverage:
	podman run --rm --network=host \
		-v "$(CURDIR):/service:Z" \
		-w /service \
		$(SWIFT_IMAGE) bash -euo pipefail -c '\
			swift test --scratch-path .build-coverage --enable-code-coverage; \
			BIN_PATH="$$(swift build --scratch-path .build-coverage --show-bin-path)"; \
			TEST_BIN="$$BIN_PATH/rivendell-forge-materialsPackageTests.xctest"; \
			PROFDATA="$$BIN_PATH/codecov/default.profdata"; \
			rm -rf coverage && mkdir -p coverage; \
			llvm-cov report "$$TEST_BIN" \
				-instr-profile="$$PROFDATA" \
				--ignore-filename-regex="$(COV_IGNORE_REGEX)"; \
			llvm-cov show "$$TEST_BIN" \
				-instr-profile="$$PROFDATA" \
				--ignore-filename-regex="$(COV_IGNORE_REGEX)" \
				--format=html --output-dir=coverage; \
			llvm-cov export "$$TEST_BIN" \
				-instr-profile="$$PROFDATA" \
				--ignore-filename-regex="$(COV_IGNORE_REGEX)" \
				--format=lcov > coverage/lcov.info; \
			echo ""; \
			echo "Coverage reports written to coverage/index.html and coverage/lcov.info" \
		'
	@test -x $(BADGE_SCRIPT) && $(BADGE_SCRIPT) README.md --from-lcov coverage/lcov.info || true

build-image:
	podman build --network=host -t rivendell-forge-materials:local -f Containerfile .
