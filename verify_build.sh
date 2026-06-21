#!/usr/bin/env bash
# Verify the Model Foundry build. Run from the project root:
#   ./verify_build.sh
# Paste the contents of build_verify.log back to continue.

set -o pipefail
LOG=build_verify.log
: > "$LOG"

echo "== crystal version ==" | tee -a "$LOG"
crystal --version 2>&1 | tee -a "$LOG"

echo -e "\n== shards install ==" | tee -a "$LOG"
shards install 2>&1 | tee -a "$LOG"

echo -e "\n== crystal build (no codegen = fast type-check) ==" | tee -a "$LOG"
# --no-codegen type-checks the whole program without emitting a binary (much faster).
crystal build src/app.cr --no-codegen 2>&1 | tee -a "$LOG"
BUILD_STATUS=$?

echo -e "\n== format check (non-fatal) ==" | tee -a "$LOG"
crystal tool format --check src 2>&1 | tee -a "$LOG"

echo -e "\n== DONE (build exit status: $BUILD_STATUS) ==" | tee -a "$LOG"
echo "Full log written to $LOG"
exit $BUILD_STATUS
