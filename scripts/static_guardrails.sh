#!/usr/bin/env bash
set -euo pipefail

# CmdRack static security, boundary, and stdout hygiene guardrails.
# Uses rg when available, falling back to macOS built-in grep.

SEARCH_CORE_CLI="Packages/CmdRackKit/Sources"
SEARCH_RACK_CORE="Packages/CmdRackKit/Sources/RackCore"
SEARCH_ALL=("Packages/CmdRackKit/Sources" "App")
UNSAFE_BRIDGE="Packages/CmdRackKit/Sources/RackCore/SysInterop/UnsafeDarwinBridge.swift"

fail=0

echo "[guardrail] Checking for forbidden print/debugPrint/dump in Core & CLI..."
if command -v rg >/dev/null 2>&1; then
    if rg -n --glob '*.swift' '\b(print|debugPrint|dump)\s*\(' "$SEARCH_CORE_CLI"; then
        echo "ERROR: Forbidden stdout print/debugPrint/dump call found in $SEARCH_CORE_CLI" >&2
        fail=1
    fi
else
    if grep -rnE --include='*.swift' '(^|[^A-Za-z0-9_.])(print|debugPrint|dump)[[:space:]]*\(' "$SEARCH_CORE_CLI"; then
        echo "ERROR: Forbidden stdout print/debugPrint/dump call found in $SEARCH_CORE_CLI" >&2
        fail=1
    fi
fi

echo "[guardrail] Checking for forbidden /bin/zsh -c or /bin/sh -c invocation..."
if command -v rg >/dev/null 2>&1; then
    if rg -n --glob '*.swift' '/bin/(z?sh).*-c' "${SEARCH_ALL[@]}"; then
        echo "ERROR: Forbidden shell -c execution pattern found." >&2
        fail=1
    fi
else
    if grep -rnE --include='*.swift' '/bin/(z?sh).*-c' "${SEARCH_ALL[@]}"; then
        echo "ERROR: Forbidden shell -c execution pattern found." >&2
        fail=1
    fi
fi

echo "[guardrail] Checking RackCore has zero SwiftUI/AppKit imports..."
if command -v rg >/dev/null 2>&1; then
    if rg -n --glob '*.swift' '^\s*((internal|public|private|fileprivate|package|@preconcurrency)\s+)*import\s+(SwiftUI|AppKit)\b' "$SEARCH_RACK_CORE"; then
        echo "ERROR: Forbidden SwiftUI/AppKit import found in headless $SEARCH_RACK_CORE" >&2
        fail=1
    fi
else
    if grep -rnE --include='*.swift' '^[[:space:]]*((internal|public|private|fileprivate|package|@preconcurrency)[[:space:]]+)*import[[:space:]]+(SwiftUI|AppKit)([^A-Za-z0-9_]|$)' "$SEARCH_RACK_CORE"; then
        echo "ERROR: Forbidden SwiftUI/AppKit import found in headless $SEARCH_RACK_CORE" >&2
        fail=1
    fi
fi

echo "[guardrail] Checking unsafe code is confined to UnsafeDarwinBridge.swift..."
unsafe_hits=""
while IFS= read -r -d '' swift_file; do
    if [[ "$swift_file" == "$UNSAFE_BRIDGE" ]]; then
        continue
    fi
    file_hits=$(awk '
        /^[[:space:]]*(\/\/|\/\*|\*)/ { next }
        {
            line = $0
            gsub(/"([^"\\]|\\.)*"/, "\"\"", line)
            sub(/\/\/.*/, "", line)
        }
        line ~ /(^|[^A-Za-z0-9_])(unsafe|Unsafe(Mutable)?(Raw)?(Buffer)?Pointer|OpaquePointer|Unmanaged)([^A-Za-z0-9_]|$)/ {
            printf "%s:%d:%s\n", FILENAME, NR, $0
        }
    ' "$swift_file")
    if [[ -n "$file_hits" ]]; then
        unsafe_hits+="$file_hits"$'\n'
    fi
done < <(find "${SEARCH_ALL[@]}" -type f -name '*.swift' -print0)

if [[ -n "$unsafe_hits" ]]; then
    printf '%s' "$unsafe_hits" >&2
    echo "ERROR: Forbidden unsafe usage found outside $UNSAFE_BRIDGE" >&2
    fail=1
fi

if [[ "$fail" -ne 0 ]]; then
    exit 1
fi

echo "[guardrail] All static security guardrails passed."
