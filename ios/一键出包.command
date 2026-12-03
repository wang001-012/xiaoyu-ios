#!/bin/bash
# macOS 上双击这个文件即可出 IPA。
# 如果双击没反应：右键 → 打开；或在「终端」里执行 chmod +x 一键出包.command
cd "$(dirname "$0")"
chmod +x build_ipa.sh 2>/dev/null
./build_ipa.sh
echo ""
echo "按回车关闭窗口"
read -r _
