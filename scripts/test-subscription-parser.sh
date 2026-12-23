#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -parse-as-library -module-cache-path "$scratch/modules" \
    "$root/YurecClient/Managers/SubscriptionParser.swift" \
    "$root/Tests/SubscriptionParserTests.swift" -o "$scratch/parser-tests"
"$scratch/parser-tests"
if [ -n "${SING_BOX_BINARY:-}" ]; then
    "$scratch/parser-tests" --emit-fixture > "$scratch/fixture.json"
    "$SING_BOX_BINARY" check -c "$scratch/fixture.json"
fi
