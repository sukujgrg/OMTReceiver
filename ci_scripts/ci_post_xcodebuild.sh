#!/bin/sh
set -eu

# Validate archived resources and packaging in Xcode Cloud after an archive action.
if [ "${CI_XCODEBUILD_ACTION:-}" = "archive" ] && [ -n "${CI_ARCHIVE_PATH:-}" ]; then
  cd "$CI_PRIMARY_REPOSITORY_PATH"
  python3 scripts/validate_distribution.py --archive "$CI_ARCHIVE_PATH"
fi
