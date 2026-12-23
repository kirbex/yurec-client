#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -parse-as-library -module-cache-path "${SWIFT_MODULE_CACHE_PATH:-$scratch/cache}" \
    -framework AppKit -framework SystemConfiguration \
    YurecClient/Managers/RouteCatalog.swift YurecClient/Managers/RouteSelection.swift \
    YurecClient/Managers/RouteProbe.swift YurecClient/Managers/AutomaticConnection.swift \
    YurecClient/Managers/SubscriptionParser.swift YurecClient/UI/AutomaticRouteMenu.swift \
    Tests/AutomaticRouteMenuTests.swift -o "$scratch/tests"
"$scratch/tests"
