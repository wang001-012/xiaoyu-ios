# -*- coding: utf-8 -*-
"""生成 iOS OTA 安装文件：manifest.plist + 安装页

用法：
    python make_manifest.py --ipa-url https://example.com/xiaoyu.ipa
    python make_manifest.py --ipa-url https://example.com/xiaoyu.ipa \
        --bundle-id com.xiaoyu.filmplayer --version 1.0 \
        --title 小宇影视 --icon icon-512.png

产物（生成到当前目录）：
    manifest.plist   给 iOS 读的安装描述
    install.html     用 Safari 打开这个页面，点按钮即可安装

注意：URL 必须是 https，iOS 拒绝 http 的 OTA 安装。
"""
import argparse
import base64
import os
import plistlib
import sys


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa-url", required=True, help="IPA 的 https 直链")
    ap.add_argument("--bundle-id", default="com.xiaoyu.filmplayer")
    ap.add_argument("--version", default="1.0")
    ap.add_argument("--title", default="小宇影视")
    ap.add_argument("--icon", default="", help="512x512 的 PNG 路径，可选")
    ap.add_argument("--out-dir", default=".")
    args = ap.parse_args()

    if not args.ipa_url.lower().startswith("https://"):
        print("!! IPA 地址必须是 https，iOS 不接受 http 的 OTA 安装")
        print("   如果你只有一个 http 地址，先用任意静态托管（对象存储/OSS）挂上去")
        return 1

    base = args.ipa_url.rsplit("/", 1)[0]
    manifest_url = base + "/manifest.plist"

    item = {
        "assets": [
            {"kind": "software-package", "url": args.ipa_url},
        ],
        "metadata": {
            "bundle-identifier": args.bundle_id,
            "bundle-version": args.version,
            "kind": "software",
            "title": args.title,
        },
    }
    if args.icon and os.path.isfile(args.icon):
        with open(args.icon, "rb") as f:
            icon_b64 = base64.b64encode(f.read()).decode("ascii")
        item["assets"].append({
            "kind": "display-image",
            "needs-shine": False,
            "url": "data:image/png;base64," + icon_b64,
        })

    manifest = {"items": [item]}

    out_dir = args.out_dir
    os.makedirs(out_dir, exist_ok=True)
    mp = os.path.join(out_dir, "manifest.plist")
    with open(mp, "wb") as f:
        plistlib.dump(manifest, f)
    print("已生成：%s（%d 字节）" % (mp, os.path.getsize(mp)))

    itms = "itms-services://?action=download-manifest&url=" + manifest_url
    html = """<!DOCTYPE html>
<html lang="zh-CN"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>安装 %(title)s</title>
<style>
  body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;
       background:#0b0b0e;color:#eee;font:16px/1.7 -apple-system,"PingFang SC",sans-serif;padding:24px}
  .card{max-width:380px;width:100%%;background:#15151b;border:1px solid #262630;border-radius:18px;padding:26px 22px;text-align:center}
  h1{font-size:20px;margin:0 0 6px;color:#e8b04b}
  p{color:#9a9aa6;font-size:13.5px;margin:8px 0}
  a.btn{display:block;margin:20px 0 10px;padding:14px;border-radius:14px;background:#e8b04b;
        color:#111;text-decoration:none;font-weight:600;font-size:16px}
  code{background:#0f0f14;padding:2px 6px;border-radius:5px;font-size:12px;color:#c9c9d4}
  .hint{text-align:left;margin-top:18px;font-size:12.5px;color:#8b8b96;line-height:1.9}
</style></head><body>
<div class="card">
  <h1>%(title)s</h1>
  <p>版本 %(version)s · %(bundle)s</p>
  <a class="btn" href="%(itms)s">安装到这台 iPhone</a>
  <p>此页面必须用 <b>Safari</b> 打开</p>
  <div class="hint">
    1. 点上面的按钮，弹出「要在"设置"中打开」→ 允许<br>
    2. 回桌面等图标出现（灰色说明正在下载）<br>
    3. 首次打开若提示「未受信任的企业级开发者」：<br>
    　 设置 → 通用 → 描述文件与设备管理 → 信任对应证书<br>
    <br>
    安装清单：<code>%(manifest)s</code>
  </div>
</div>
</body></html>
""" % {
        "title": args.title,
        "version": args.version,
        "bundle": args.bundle_id,
        "itms": itms,
        "manifest": manifest_url,
    }

    hp = os.path.join(out_dir, "install.html")
    with open(hp, "w", encoding="utf-8", newline="\n") as f:
        f.write(html)
    print("已生成：%s" % hp)
    print("")
    print("把 manifest.plist 和 IPA 放到同一个目录，Safari 打开：")
    print("  " + base + "/install.html")
    return 0


if __name__ == "__main__":
    sys.exit(main())
