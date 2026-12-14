#!/usr/bin/env bash
# 编译 Swift 项目并打包为独立开发版 Simple Snip Dev.app（非隐藏目录 + 自动签名 + 避免与正式版冲突）
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Simple Snip Dev"
DEV_BUNDLE_ID="com.cloudcr.simplescreenshot.dev"
RELEASE_APP_NAME="Simple Snip"
BINARY_NAME="MacScreenshot"
BUILD_DIR=".build/release"
OUT_DIR="dev-app"
APP_DIR="${OUT_DIR}/${APP_NAME}.app"
PLIST="${APP_DIR}/Contents/Info.plist"
MACOS_DIR="${APP_DIR}/Contents/MacOS"

echo ">> Building ${APP_NAME}..."
swift build -c release 2>&1

echo ">> Packaging as ${APP_DIR}..."
rm -rf "${APP_DIR}"
mkdir -p "${MACOS_DIR}" "${APP_DIR}/Contents/Resources/Licenses"
cp "${BUILD_DIR}/${BINARY_NAME}" "${MACOS_DIR}/${APP_NAME}"
cp App/Info.plist "${PLIST}"
cp App/AppIcon.icns "${APP_DIR}/Contents/Resources/AppIcon.icns"
cp App/PrivacyInfo.xcprivacy "${APP_DIR}/Contents/Resources/PrivacyInfo.xcprivacy"
cp App/Licenses/COPYING App/Licenses/PATENTS "${APP_DIR}/Contents/Resources/Licenses/"

# 写入独立的 Dev 名称、可执行文件名和 Bundle ID，避免与正式版冲突
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${DEV_BUNDLE_ID}" "${PLIST}"
/usr/libexec/PlistBuddy -c "Set :CFBundleName ${APP_NAME}" "${PLIST}"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName ${APP_NAME}" "${PLIST}"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable ${APP_NAME}" "${PLIST}"

# 优先使用本机 Apple Development / Developer ID 签名，保证重编后 macOS 保留屏幕录制授权
SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:|Developer ID Application:/ {print $2; exit}')"
if [[ -n "${SIGN_IDENTITY}" ]]; then
    echo ">> Signing with: ${SIGN_IDENTITY}"
    codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_DIR}"
else
    echo ">> Signing ad-hoc (no Apple Development / Developer ID identity found)..."
    codesign --force --deep --sign - "${APP_DIR}"
fi

# 检查正式版是否在运行，若有则先关闭以避免全局快捷键冲突
if pgrep -x "${RELEASE_APP_NAME}" >/dev/null 2>&1; then
    echo ">> Detected running release '${RELEASE_APP_NAME}', closing it to avoid hotkey conflict..."
    pkill -x "${RELEASE_APP_NAME}" 2>/dev/null || true
    sleep 0.3
fi

# 关闭之前的开发版实例
pkill -x "${BINARY_NAME}" 2>/dev/null || true
pkill -x "${APP_NAME}" 2>/dev/null || true
sleep 0.3

echo ">> Launching ${APP_DIR}..."
open -n "${APP_DIR}"
echo ">> Done. Look for '${APP_NAME}' in the menu bar (and in Screen Recording settings)."
