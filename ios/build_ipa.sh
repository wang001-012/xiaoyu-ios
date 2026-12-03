#!/bin/bash
# 小宇影视 · 一键出 IPA（在 macOS 上运行，需要 Xcode）
#
# 两种用法：
#   1) 双击运行（或 ./build_ipa.sh 不带参数）→ 按提示输入，最省事
#   2) 命令行：
#        ./build_ipa.sh <TEAM_ID> "<描述文件名>" [development|ad-hoc|enterprise] [BundleID]
#
# TEAM_ID      ：10 位，形如 A1B2C3D4E5（Apple 后台 Membership 页 / Xcode 账号页）
# 描述文件名   ：Apple 后台里那份描述文件的 Name（不是文件名，别带 .mobileprovision）
# 导出方式     ：ad-hoc（指定设备）/ enterprise（企业不限设备）/ development（调试）
# BundleID     ：可选，默认 com.xiaoyu.filmplayer，必须与描述文件里的 App ID 一致
#
# 脚本会自动：把最新的离线页面塞进工程 → 按你的 BundleID 生成导出配置 →
#             编译归档 → 导出 IPA，最后告诉你文件在哪。

set -e
cd "$(dirname "$0")"

GREEN="\033[32m"; RED="\033[31m"; YELLOW="\033[33m"; DIM="\033[2m"; RESET="\033[0m"

say()  { printf "%b\n" "$1"; }
ok()   { printf "${GREEN}%s${RESET}\n" "$1"; }
warn() { printf "${YELLOW}%s${RESET}\n" "$1"; }
die()  { printf "${RED}%s${RESET}\n" "$1"; exit 1; }

command -v xcodebuild >/dev/null 2>&1 || die "没找到 xcodebuild。请先装 Xcode（App Store 免费），再运行本脚本。"

TEAM_ID="${1:-}"
PROFILE="${2:-}"
METHOD="${3:-}"
BUNDLE_ID="${4:-${BUNDLE_ID:-com.xiaoyu.filmplayer}}"

# ---------- 交互模式 ----------
if [ -z "$TEAM_ID" ] || [ -z "$PROFILE" ]; then
  say ""
  say "================================================"
  say "   小宇影视 · 出 IPA"
  say "================================================"
  say ""
  say "${DIM}先列出本机已装的签名证书：${RESET}"
  security find-identity -v -p codesigning 2>/dev/null | sed 's/^/    /' || true
  say ""
  printf "Team ID（10 位，如 A1B2C3D4E5）："
  read -r TEAM_ID
  printf "描述文件名（Apple 后台里的 Name）："
  read -r PROFILE
  say ""
  say "导出方式：1) ad-hoc（指定设备，最常用）  2) enterprise（企业不限设备）  3) development（调试）"
  printf "选 [1]："
  read -r pick
  case "${pick:-1}" in
    2) METHOD="enterprise" ;;
    3) METHOD="development" ;;
    *) METHOD="ad-hoc" ;;
  esac
  printf "Bundle ID [%s]：" "$BUNDLE_ID"
  read -r bid
  [ -n "$bid" ] && BUNDLE_ID="$bid"
fi

[ -n "$METHOD" ] || METHOD="ad-hoc"
case "$METHOD" in
  development|ad-hoc|enterprise) ;;
  *) die "导出方式只能是 development / ad-hoc / enterprise" ;;
esac
[ -n "$TEAM_ID" ] || die "Team ID 不能为空"
[ -n "$PROFILE" ]  || die "描述文件名不能为空"

# ---------- 1) 同步最新离线页面 ----------
SRC_HTML="../小宇影视离线版.html"
if [ -f "$SRC_HTML" ]; then
  cp -f "$SRC_HTML" "XiaoyuFilm/offline.html"
  ok "已同步页面：$(du -h XiaoyuFilm/offline.html | cut -f1)"
elif [ ! -f "XiaoyuFilm/offline.html" ]; then
  die "缺少 XiaoyuFilm/offline.html，请先在电脑上生成离线单文件"
else
  warn "用的是工程里现有的 offline.html（根目录没有找到新版本）"
fi

# ---------- 2) 按真实 BundleID 生成导出配置 ----------
rm -rf build
mkdir -p build
EXPORT_PLIST="build/ExportOptions-$METHOD.plist"
/usr/bin/python3 - "$EXPORT_PLIST" "$METHOD" "$BUNDLE_ID" "$PROFILE" "$TEAM_ID" <<'PY'
import plistlib, sys
path, method, bundle, profile, team = sys.argv[1:6]
cert = "iPhone Developer" if method == "development" else "iPhone Distribution"
d = {
    "method": method,
    "signingStyle": "manual",
    "signingCertificate": cert,
    "stripSwiftSymbols": True,
    "compileBitcode": False,
    "destination": "export",
    "teamID": team,
    "provisioningProfiles": {bundle: profile},
}
with open(path, "wb") as f:
    plistlib.dump(d, f)
print("导出配置：" + path + "  (" + method + ", " + bundle + " -> " + profile + ")")
PY

# ---------- 3) 归档 ----------
say ""
say "${DIM}正在编译，约 1-3 分钟…${RESET}"
set +e
xcodebuild \
  -project XiaoyuFilm.xcodeproj \
  -scheme XiaoyuFilm \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -archivePath build/XiaoyuFilm.xcarchive \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  PROVISIONING_PROFILE_SPECIFIER="$PROFILE" \
  CODE_SIGN_STYLE=Manual \
  PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
  archive > build/archive.log 2>&1
RC=$?
set -e
if [ $RC -ne 0 ]; then
  say ""
  die "编译失败。下面是最相关的几行错误（完整日志：ios/build/archive.log）："
fi
ok "编译完成"

# ---------- 4) 导出 IPA ----------
say "${DIM}正在导出 IPA…${RESET}"
set +e
xcodebuild -exportArchive \
  -archivePath build/XiaoyuFilm.xcarchive \
  -exportOptionsPlist "$EXPORT_PLIST" \
  -exportPath build/ipa > build/export.log 2>&1
RC=$?
set -e
if [ $RC -ne 0 ]; then
  say ""
  grep -iE "error|fail|provision|certificate|entitlement" build/export.log | head -12
  die "导出失败（完整日志：ios/build/export.log）"
fi

IPA=$(ls build/ipa/*.ipa 2>/dev/null | head -1)
[ -n "$IPA" ] || die "导出失败：build/ipa 里没有 .ipa"

SIZE=$(du -h "$IPA" | cut -f1)
say ""
say "================================================"
ok  "IPA 已生成"
say "  路径：$(pwd)/$IPA"
say "  大小：$SIZE"
say "  Bundle ID：$BUNDLE_ID"
say "  方式：$METHOD"
say "================================================"
say ""
say "装到手机（任选一种）："
say "  · Mac：打开「Apple Configurator」，把 IPA 拖到设备上"
say "  · Windows：爱思助手 → 工具箱 → IPA 签名/安装；或 Sideloadly 拖入"
say "  · 远程：python3 make_manifest.py --ipa-url https://你的域名/xiaoyu.ipa"
say ""
open build/ipa 2>/dev/null || true
