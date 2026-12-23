#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
: "${SING_BOX_BINARY:?Set SING_BOX_BINARY to a local sing-box executable}"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -parse-as-library -module-cache-path "${SWIFT_MODULE_CACHE_PATH:-$scratch/cache}" \
    -framework SystemConfiguration \
    YurecClient/Managers/RouteCatalog.swift YurecClient/Managers/RouteSelection.swift \
    YurecClient/Managers/RouteProbe.swift YurecClient/Managers/AutomaticConnection.swift \
    YurecClient/Managers/SubscriptionParser.swift Tests/RouteSessionTests.swift -o "$scratch/tests"
"$scratch/tests" "$SING_BOX_BINARY"
