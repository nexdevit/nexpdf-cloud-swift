#!/bin/sh
# Runs the Swift client's tests against a running mock (NEXPDF_MOCK_URL, default http://127.0.0.1:4010).
# Tests run one at a time (no --parallel): the mock's records are global.
set -e
cd "$(dirname "$0")"
export NEXPDF_MOCK_URL="${NEXPDF_MOCK_URL:-http://127.0.0.1:4010}"
swift test
