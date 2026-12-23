#!/bin/sh
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(dirname "$script_dir")
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/yurec-subscription-import-tests.XXXXXX")
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -parse-as-library -module-cache-path "${SWIFT_MODULE_CACHE_PATH:-$test_dir/modules}" \
    -framework AppKit -framework IOKit \
    "$repo_root/YurecClient/Managers/ProfileManager.swift" \
    "$repo_root/YurecClient/Managers/RouteCatalog.swift" \
    "$repo_root/YurecClient/Managers/RouteSelectorStore.swift" \
    "$repo_root/YurecClient/Managers/SubscriptionParser.swift" \
    "$repo_root/Tests/SubscriptionImportTests.swift" -o "$test_dir/tests"
"$test_dir/tests" "$test_dir"
