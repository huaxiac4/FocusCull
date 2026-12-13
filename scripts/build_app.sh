#!/usr/bin/env bash
set -euo pipefail

# FocusCull macOS 应用打包脚本
# 输出：dist/release/FocusCull.app（Universal: arm64 + x86_64）与 dist/release/focuscull-tool

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"

# 1. 优先使用完整 Xcode 工具链，否则回退到当前 swift
if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    echo "==> 使用 Xcode 工具链：${DEVELOPER_DIR}"
else
    echo "==> 未检测到 /Applications/Xcode.app，回退使用系统当前 swift：$(command -v swift)"
fi

swift --version

# 2. 若图标不存在，先生成 AppIcon.icns
ICON_PATH="${PROJECT_ROOT}/Resources/AppIcon.icns"
if [[ ! -f "${ICON_PATH}" ]]; then
    echo "==> 未检测到 Resources/AppIcon.icns，正在运行 scripts/generate_icon.swift..."
    swift "${PROJECT_ROOT}/scripts/generate_icon.swift"
fi

# 3. 编译 Universal (arm64 + x86_64) Release 二进制
DIST_DIR="${PROJECT_ROOT}/dist/release"
APP_BUNDLE="${DIST_DIR}/FocusCull.app"
APP_MACOS_DIR="${APP_BUNDLE}/Contents/MacOS"
APP_RESOURCES_DIR="${APP_BUNDLE}/Contents/Resources"
TOOL_OUTPUT="${DIST_DIR}/focuscull-tool"

rm -rf "${APP_BUNDLE}" "${TOOL_OUTPUT}"
mkdir -p "${APP_MACOS_DIR}" "${APP_RESOURCES_DIR}"

HOST_ARCH="$(uname -m)"
ARM64_OK=0
X86_64_OK=0

ARM64_SCRATCH="${PROJECT_ROOT}/.build/release-arm64"
X86_64_SCRATCH="${PROJECT_ROOT}/.build/release-x86_64"

echo "==> 正在编译 arm64 Release..."
if swift build --disable-sandbox --scratch-path "${ARM64_SCRATCH}" -c release --arch arm64 --product FocusCull \
   && swift build --disable-sandbox --scratch-path "${ARM64_SCRATCH}" -c release --arch arm64 --product focuscull-tool; then
    ARM64_OK=1
else
    echo "⚠️  arm64 架构编译失败（可能是当前 SDK 或工具链不支持交叉编译）。"
fi

echo "==> 正在编译 x86_64 Release..."
if swift build --disable-sandbox --scratch-path "${X86_64_SCRATCH}" -c release --arch x86_64 --product FocusCull \
   && swift build --disable-sandbox --scratch-path "${X86_64_SCRATCH}" -c release --arch x86_64 --product focuscull-tool; then
    X86_64_OK=1
else
    echo "⚠️  x86_64 架构编译失败（可能是当前 SDK 或工具链不支持交叉编译）。"
fi

ARM64_BIN_DIR="$(swift build --disable-sandbox --scratch-path "${ARM64_SCRATCH}" -c release --arch arm64 --show-bin-path 2>/dev/null || echo "${ARM64_SCRATCH}/arm64-apple-macosx/release")"
X86_64_BIN_DIR="$(swift build --disable-sandbox --scratch-path "${X86_64_SCRATCH}" -c release --arch x86_64 --show-bin-path 2>/dev/null || echo "${X86_64_SCRATCH}/x86_64-apple-macosx/release")"

if [[ "${ARM64_OK}" -eq 1 && "${X86_64_OK}" -eq 1 ]]; then
    echo "==> 正在使用 lipo 合成 Universal (arm64 + x86_64) 可执行文件..."
    lipo -create \
        "${ARM64_BIN_DIR}/FocusCull" \
        "${X86_64_BIN_DIR}/FocusCull" \
        -output "${APP_MACOS_DIR}/FocusCull"

    lipo -create \
        "${ARM64_BIN_DIR}/focuscull-tool" \
        "${X86_64_BIN_DIR}/focuscull-tool" \
        -output "${TOOL_OUTPUT}"
elif [[ "${ARM64_OK}" -eq 1 ]]; then
    echo "⚠️  仅 arm64 编译成功，本次将输出 arm64 单架构包。"
    echo "    如需 Universal 包，请安装完整 Xcode 并确保 x86_64 macOS SDK 可用。"
    cp "${ARM64_BIN_DIR}/FocusCull" "${APP_MACOS_DIR}/FocusCull"
    cp "${ARM64_BIN_DIR}/focuscull-tool" "${TOOL_OUTPUT}"
elif [[ "${X86_64_OK}" -eq 1 ]]; then
    echo "⚠️  仅 x86_64 编译成功，本次将输出 x86_64 单架构包。"
    echo "    如需 Universal 包，请安装完整 Xcode 并确保 arm64 macOS SDK 可用。"
    cp "${X86_64_BIN_DIR}/FocusCull" "${APP_MACOS_DIR}/FocusCull"
    cp "${X86_64_BIN_DIR}/focuscull-tool" "${TOOL_OUTPUT}"
else
    echo "❌ arm64 与 x86_64 均编译失败，请检查编译器错误输出。"
    exit 1
fi

chmod +x "${APP_MACOS_DIR}/FocusCull" "${TOOL_OUTPUT}"

# 4. 组装标准 macOS App Bundle
cp "${PROJECT_ROOT}/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
cp "${ICON_PATH}" "${APP_RESOURCES_DIR}/AppIcon.icns"
printf "APPL????" > "${APP_BUNDLE}/Contents/PkgInfo"

# 5. Ad-hoc 签名
echo "==> 正在执行 ad-hoc 签名..."
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --force --sign - "${TOOL_OUTPUT}"

# 6. 校验产物
echo "==> 打包完成！"
echo "    App Bundle: ${APP_BUNDLE}"
echo "    CLI Tool:   ${TOOL_OUTPUT}"
echo "==> 架构校验："
lipo -info "${APP_MACOS_DIR}/FocusCull"
lipo -info "${TOOL_OUTPUT}"
