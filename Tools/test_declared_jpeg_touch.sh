#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work_dir="$(mktemp -d /private/tmp/carwithin-jpeg-touch.XXXXXX)"
trap 'rm -rf "$work_dir"' EXIT

python3 Tools/test_declared_jpeg_touch_loopback.py

swiftc -parse-as-library -swift-version 5 \
  Sources/TDSCarKitCore/{Binary,Localization,DeclaredJPEGTouchAdapter}.swift \
  App/{CarPlayControls,DeclaredJPEGProtocol,DeclaredJPEGTouchInput,NinebotUDPSocket,TailingDisplayProfile,TailingProtocol,TailingSocket,VehiclePreset,Zeeho62MediaSize}.swift \
  Tools/DeclaredJPEGTouchSmoke.swift -o "$work_dir/declared-jpeg-touch-smoke"
"$work_dir/declared-jpeg-touch-smoke"
