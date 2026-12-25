#!/bin/bash
# Xcode Cloud cannot build a Swift package on its own, so the checks run here.
set -euo pipefail
cd "$CI_PRIMARY_REPOSITORY_PATH"
./check.sh
if [[ -n "${CI_TAG:-}" ]]; then
  test "$CI_TAG" = "v$(.build/release/illume --version | cut -d' ' -f2)"
fi
