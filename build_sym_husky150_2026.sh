#!/bin/bash
# 在 macOS + Xcode 上编译带「三阳哈士奇150 26款」Yunmo 适配的 CarWithin iOS IPA
# 用法：把本脚本和 sym_husky150_2026.patch 放进 CarWithin 仓库根目录后运行
#   bash build_sym_husky150_2026.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"
BUNDLE_ID="com.hanlinzhou.SameDeviceCarPlayPoC"

echo "[1/5] 应用三阳哈士奇150 26款补丁（已合入则跳过）"
if ! grep -q "symHusky150_2026" App/MotorcycleProfile.swift; then
  git apply --check sym_husky150_2026.patch
  git apply sym_husky150_2026.patch
fi

echo "[2/5] 从 v1.2.2 官方未签名 IPA 提取 MFi 身份资源（可选）"
if curl -fL --retry 2 -o /tmp/CarWithin-1.2.2-unsigned.ipa \
    "https://github.com/xmz28/CarWithin/releases/download/v1.2.2/CarWithin-1.2.2-unsigned.ipa"; then
  rm -rf /tmp/cw_official && mkdir -p /tmp/cw_official
  unzip -oq /tmp/CarWithin-1.2.2-unsigned.ipa 'Payload/*' -d /tmp/cw_official
  APP=$(find /tmp/cw_official/Payload -maxdepth 1 -name '*.app' | head -1)
  mkdir -p App/BundledIdentity
  for f in certificate.p7b leaf.cer private.x963; do
    if [ -f "$APP/$f" ]; then
      cp -f "$APP/$f" App/BundledIdentity/
      echo "  已装入 $f"
    fi
  done
fi

echo "[3/5] 生成 Xcode 工程"
TDS_BUNDLE_IDENTIFIER="$BUNDLE_ID" python3 Tools/generate_project.py

echo "[4/5] 编译 iphoneos arm64"
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO \
  -derivedDataPath build/husky \
  PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO

echo "[5/5] 打包 IPA"
APP="build/husky/Build/Products/Release-iphoneos/TDSCarKit.app"
rm -rf Payload && mkdir -p Payload
cp -R "$APP" Payload/
zip -qry CarWithin-SYMHusky150-2026-unsigned.ipa Payload
printf '\n完成: %s\n' "$ROOT/CarWithin-SYMHusky150-2026-unsigned.ipa"
