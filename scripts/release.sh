#!/bin/zsh
# 构建可分发的签名 + 公证版 Earpiece.app 与拖拽安装 DMG（消除 macOS Gatekeeper「无法验证开发者」提示）。
#
# 用法：
#   scripts/release.sh                                   # 构建 Universal (arm64+x86_64) 签名 DMG + SHA256
#   scripts/release.sh --notarize                        # Universal 签名 + Apple 公证 + 装订票据 + SHA256
#   scripts/release.sh --notarize --also-intel           # 同时额外产出纯 Intel (x86_64) 签名公证版 DMG + SHA256
#   VERSION=0.2.0 scripts/release.sh --notarize --publish  # 额外自动创建 GitHub Release 并上传资产
#
# 可在 scripts/.env.local（已 gitignore）配置本机参数：
#   DEVELOPMENT_TEAM="<你的TeamID>"
#   NOTARY_PROFILE="Earpiece-Notary"
#
# 首次开启 --notarize 前，只需把 Apple ID 专用密码存进本机钥匙串一次：
#   xcrun notarytool store-credentials "Earpiece-Notary" \
#     --apple-id "<你的AppleID邮箱>" \
#     --team-id "<你的TeamID>" \
#     --password "<App专用密码>"
set -euo pipefail

ROOT="${0:A:h:h}"
cd "$ROOT"

if [[ -f "$ROOT/scripts/.env.local" ]]; then
  source "$ROOT/scripts/.env.local"
fi

NOTARIZE=0
PUBLISH=0
ALSO_INTEL=0
NOTARY_PROFILE="${NOTARY_PROFILE:-Earpiece-Notary}"
VERSION="${VERSION:-}"

for arg in "$@"; do
  case "$arg" in
    --notarize) NOTARIZE=1 ;;
    --publish) PUBLISH=1 ;;
    --also-intel) ALSO_INTEL=1 ;;
    *) echo "未知参数: $arg" >&2; exit 2 ;;
  esac
done

IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep 'Developer ID Application' | head -1 | awk '{print $2}' || true)"
if [[ -z "$IDENTITY" ]]; then
  echo "错误：本机钥匙串未找到 'Developer ID Application' 证书，无法构建免安全警告安装包。" >&2
  exit 1
fi
echo "==> 使用分发证书: $IDENTITY"

echo "==> 生成 Xcode 工程并编译 Universal Release (arm64 + x86_64)..."
xcodegen generate >/dev/null

typeset -a build_args
build_args=(
  -project Earpiece.xcodeproj
  -scheme Earpiece
  -configuration Release
  -derivedDataPath build/DerivedDataRelease
  ARCHS="arm64 x86_64"
  ONLY_ACTIVE_ARCH=NO
  CODE_SIGN_STYLE=Manual
  CODE_SIGN_IDENTITY="-"
)
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
  build_args+=(DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM")
fi
if [[ -n "$VERSION" ]]; then
  build_args+=(MARKETING_VERSION="$VERSION")
fi

xcodebuild "${build_args[@]}" build >/dev/null

BUILT_APP="$ROOT/build/DerivedDataRelease/Build/Products/Release/Earpiece.app"
typeset -a cli_slices
cli_slices=()
for arch in arm64 x86_64; do
  swift build -c release --arch "$arch" --product aearctl
  cli_slices+=("$(swift build -c release --arch "$arch" --show-bin-path)/aearctl")
done
lipo -create "${cli_slices[@]}" -output "$BUILT_APP/Contents/MacOS/aearctl"
lipo "$BUILT_APP/Contents/MacOS/aearctl" -verify_arch arm64 x86_64

BUILT_ARCHS="$(lipo -archs "$BUILT_APP/Contents/MacOS/Earpiece")"
echo "==> 编译完成，主程序架构: $BUILT_ARCHS"
if [[ "$BUILT_ARCHS" != *"x86_64"* || "$BUILT_ARCHS" != *"arm64"* ]]; then
  echo "错误：预期 Universal (arm64 + x86_64)，实际架构为: $BUILT_ARCHS" >&2
  exit 1
fi

if [[ -z "$VERSION" ]]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$BUILT_APP/Contents/Info.plist" 2>/dev/null || echo '0.2.0')"
fi

DIST_DIR="$ROOT/dist"
ENTITLEMENTS="$ROOT/A-ear/A-ear.entitlements"
mkdir -p "$DIST_DIR"

sign_and_package_dmg() {
  local src_app="$1"
  local dmg_name="$2"
  local thin_arch="${3:-}"
  local keep_app_path="${4:-}"

  local work_app="$DIST_DIR/.work-${dmg_name%.dmg}.app"
  local stage_dir="$DIST_DIR/.stage-${dmg_name%.dmg}"
  local dmg_path="$DIST_DIR/$dmg_name"
  local sha_path="${dmg_path}.sha256"

  rm -rf "$work_app" "$stage_dir" "$dmg_path" "$sha_path"
  cp -R "$src_app" "$work_app"

  if [[ -n "$thin_arch" ]]; then
    echo "==> 提取纯 ${thin_arch} 架构二进制..."
    while IFS= read -r -d '' file; do
      local archs
      archs="$(lipo -archs "$file" 2>/dev/null || true)"
      if [[ -z "$archs" ]]; then
        continue
      fi
      if [[ "$archs" != *"$thin_arch"* ]]; then
        echo "错误：二进制 $file 缺少 ${thin_arch} 切片（仅有: $archs）" >&2
        exit 1
      fi
      if [[ "$archs" == *" "* ]]; then
        lipo -thin "$thin_arch" "$file" -output "${file}.thin"
        mv "${file}.thin" "$file"
      fi
    done < <(find "$work_app/Contents" -type f -perm -111 -print0)
  fi

  echo "==> 深度签名嵌套库与主程序（${dmg_name}，Hardened Runtime + Timestamp）..."
  find "$work_app/Contents" \( -name "*.dylib" -o -name "*.framework" -o -name "*.xpc" \) -print0 | while IFS= read -r -d '' item; do
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$item"
  done
  codesign --force --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS" \
    --sign "$IDENTITY" "$work_app/Contents/MacOS/aearctl"
  codesign --force --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS" \
    --sign "$IDENTITY" "$work_app"

  codesign --verify --deep --strict --verbose=2 "$work_app"
  echo "==> App 签名校验通过 (${dmg_name}, 架构: $(lipo -archs "$work_app/Contents/MacOS/Earpiece"))"

  echo "==> 打包拖拽安装 DMG: $dmg_path"
  mkdir -p "$stage_dir"
  cp -R "$work_app" "$stage_dir/Earpiece.app"
  ln -s /Applications "$stage_dir/Applications"

  hdiutil create -volname "Earpiece" -srcfolder "$stage_dir" -ov -format UDZO "$dmg_path" >/dev/null
  rm -rf "$stage_dir"

  codesign --force --timestamp --sign "$IDENTITY" "$dmg_path"
  echo "==> DMG 已生成并签名: $dmg_path"

  if [[ "$NOTARIZE" -eq 1 ]]; then
    echo "==> 提交 Apple 公证（$dmg_name，profile: $NOTARY_PROFILE）..."
    xcrun notarytool submit "$dmg_path" --keychain-profile "$NOTARY_PROFILE" --wait
    echo "==> 装订公证票据到 DMG..."
    xcrun stapler staple "$dmg_path"
    xcrun stapler validate "$dmg_path"
    echo "==> 公证完成：$dmg_name"
  fi

  # Generate SHA-256 AFTER notarization/stapling so the checksum matches the final distributed DMG.
  (cd "$DIST_DIR" && shasum -a 256 "$dmg_name" > "${dmg_name}.sha256")
  echo "==> SHA-256 校验文件已生成: $sha_path"

  if [[ -n "$keep_app_path" ]]; then
    rm -rf "$keep_app_path"
    mv "$work_app" "$keep_app_path"
  else
    rm -rf "$work_app"
  fi
}

APP="$DIST_DIR/Earpiece.app"
DMG_NAME="Earpiece-${VERSION}.dmg"
DMG="$DIST_DIR/$DMG_NAME"
SHA_FILE="${DMG}.sha256"

sign_and_package_dmg "$BUILT_APP" "$DMG_NAME" "" "$APP"

typeset -a release_assets
release_assets=("$DMG" "$SHA_FILE")

DAEMON_ARM64_NAME="earpiece-daemon-darwin-arm64.tar.gz"
DAEMON_ARM64_TAR="$DIST_DIR/$DAEMON_ARM64_NAME"
rm -f "$DAEMON_ARM64_TAR" "${DAEMON_ARM64_TAR}.sha256"
COPYFILE_DISABLE=1 tar -czf "$DAEMON_ARM64_TAR" -C "$APP/Contents/MacOS" aearctl
(cd "$DIST_DIR" && shasum -a 256 "$DAEMON_ARM64_NAME" > "${DAEMON_ARM64_NAME}.sha256")
release_assets+=("$DAEMON_ARM64_TAR" "${DAEMON_ARM64_TAR}.sha256")

if [[ "$ALSO_INTEL" -eq 1 ]]; then
  INTEL_DMG_NAME="Earpiece-${VERSION}-intel-x86_64.dmg"
  INTEL_DMG="$DIST_DIR/$INTEL_DMG_NAME"
  INTEL_SHA="${INTEL_DMG}.sha256"
  INTEL_APP="$DIST_DIR/.intel-Earpiece.app"
  sign_and_package_dmg "$BUILT_APP" "$INTEL_DMG_NAME" "x86_64" "$INTEL_APP"
  release_assets+=("$INTEL_DMG" "$INTEL_SHA")

  DAEMON_X64_NAME="earpiece-daemon-darwin-x64.tar.gz"
  DAEMON_X64_TAR="$DIST_DIR/$DAEMON_X64_NAME"
  rm -f "$DAEMON_X64_TAR" "${DAEMON_X64_TAR}.sha256"
  COPYFILE_DISABLE=1 tar -czf "$DAEMON_X64_TAR" -C "$INTEL_APP/Contents/MacOS" aearctl
  rm -rf "$INTEL_APP"
  (cd "$DIST_DIR" && shasum -a 256 "$DAEMON_X64_NAME" > "${DAEMON_X64_NAME}.sha256")
  release_assets+=("$DAEMON_X64_TAR" "${DAEMON_X64_TAR}.sha256")
fi

if [[ "$NOTARIZE" -ne 1 ]]; then
  echo ""
  echo "提示：已完成 Developer ID 签名与 Hardened Runtime 打包。"
  echo "若要发给其他 Mac 且彻底消除「Apple 无法检查其是否包含恶意软件」提示，请执行："
  echo "  scripts/release.sh --notarize --also-intel"
fi

if [[ "$PUBLISH" -eq 1 ]]; then
  TAG="v${VERSION}"
  echo "==> 发布 GitHub Release $TAG..."
  gh release create "$TAG" "${release_assets[@]}" \
    --title "Earpiece ${TAG}" \
    --generate-notes
  echo "==> GitHub Release $TAG 已发布！"
fi
