#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/carwithin-tianying.XXXXXX")"
trap 'rm -rf "$work"' EXIT
common=(
  "$root/Sources/TDSCarKitCore/Localization.swift"
  "$root/App/TailingProtocol.swift"
  "$root/App/TailingDisplayProfile.swift"
  "$root/App/Zeeho62MediaSize.swift"
  "$root/App/TianyingTS150CProtocol.swift"
)
"${SWIFTC:-swiftc}" -swift-version 5 "${common[@]}" "$root/Tools/TianyingTS150CProtocolSmoke.swift" -o "$work/protocol"
"$work/protocol"
if [[ $(uname -s) == Darwin ]]; then
  "${SWIFTC:-swiftc}" -swift-version 5 "${common[@]}" \
    "$root/App/TailingSocket.swift" "$root/App/TailingIdentity.swift" \
    "$root/App/TianyingTS150CIdentity.swift" "$root/App/TianyingTS150CConnection.swift" \
    "$root/Sources/TDSCarKitCore/Binary.swift" "$root/App/NinebotProtocol.swift" "$root/App/NinebotH264Encoder.swift" \
    "$root/Tools/TianyingTS150CInstrumentSmoke.swift" -o "$work/instrument"
  "$work/instrument"
fi
