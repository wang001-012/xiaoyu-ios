# -*- coding: utf-8 -*-
"""把证书和描述文件整理成「可直接填进 GitHub Secrets」的清单

用法：
    python prepare_signing.py --p12 cert.p12 --profile profile.mobileprovision
    python prepare_signing.py --p12 cert.p12 --profile profile.mobileprovision --out secrets

会做四件事：
  1. 从 .mobileprovision 里读出描述文件名、Team ID、Bundle ID、到期时间、设备数
  2. 把 p12 和描述文件转成 base64
  3. 生成 secrets.txt（6 个值一条一条列好，复制粘贴即可）
  4. 顺手检查 Bundle ID 和工程里的默认值是否一致，避免签名失败

不需要装任何第三方库，Windows 上直接跑。
"""
import argparse
import base64
import datetime
import os
import plistlib
import re
import sys


def load_profile(path):
    """mobileprovision 是 CMS 包着的 plist，直接切出 XML 段解析，不依赖 openssl"""
    with open(path, "rb") as f:
        raw = f.read()
    i = raw.find(b"<?xml")
    j = raw.find(b"</plist>")
    if i < 0 or j < 0:
        raise ValueError("这个文件不像 .mobileprovision（找不到内嵌 plist）")
    return plistlib.loads(raw[i:j + len(b"</plist>")])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--p12", required=True)
    ap.add_argument("--profile", required=True)
    ap.add_argument("--out", default=".", help="输出目录")
    args = ap.parse_args()

    for p in (args.p12, args.profile):
        if not os.path.isfile(p):
            print("文件不存在：%s" % p)
            return 1

    prof = load_profile(args.profile)
    name = prof.get("Name") or ""
    team = (prof.get("TeamIdentifier") or [""])[0]
    ent = prof.get("Entitlements") or {}
    appid = ent.get("application-identifier") or ""
    # application-identifier 形如 TEAMID.com.xxx.yyy
    bundle = appid.split(".", 1)[1] if "." in appid else ""
    # 通配符证书（com.xxx.*）要提醒
    wildcard = bundle.endswith(".*")
    devices = prof.get("ProvisionedDevices") or []
    all_devices = bool(prof.get("ProvisionsAllDevices"))
    expire = prof.get("ExpirationDate")
    if isinstance(expire, datetime.datetime):
        expire_s = expire.strftime("%Y-%m-%d")
        now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
        days = (expire - now).days
    else:
        expire_s, days = "未知", 0

    if all_devices:
        kind = "enterprise（企业，任意设备）"
        method = "enterprise"
    elif devices:
        kind = "ad-hoc / development（限 %d 台已注册设备）" % len(devices)
        method = "ad-hoc"
    else:
        kind = "App Store（只能上架，不能这样装）"
        method = "ad-hoc"

    with open(args.p12, "rb") as f:
        p12_b64 = base64.b64encode(f.read()).decode("ascii")
    with open(args.profile, "rb") as f:
        prof_b64 = base64.b64encode(f.read()).decode("ascii")

    os.makedirs(args.out, exist_ok=True)
    out = os.path.join(args.out, "secrets.txt")
    lines = []
    lines.append("小宇影视 · 签名信息（填进 GitHub Secrets 用）")
    lines.append("=" * 56)
    lines.append("")
    lines.append("描述文件名（Profile Name）：%s" % name)
    lines.append("Team ID：%s" % team)
    lines.append("Bundle ID：%s%s" % (bundle, "  ← 通配符证书，装哪个包都行" if wildcard else ""))
    lines.append("证书类型：%s" % kind)
    lines.append("建议导出方式：%s" % method)
    lines.append("到期时间：%s（还剩 %d 天）" % (expire_s, days))
    lines.append("")
    lines.append("=" * 56)
    lines.append("下面 6 个值，对应 GitHub 仓库 Settings → Secrets → Actions")
    lines.append("=" * 56)
    lines.append("")
    lines.append("TEAM_ID")
    lines.append(team)
    lines.append("")
    lines.append("PROFILE_NAME")
    lines.append(name)
    lines.append("")
    lines.append("BUNDLE_ID")
    lines.append(bundle.rstrip(".*") if wildcard else bundle)
    lines.append("")
    lines.append("P12_PASSWORD")
    lines.append("（填你 p12 的密码，这里读不出来）")
    lines.append("")
    lines.append("P12_BASE64")
    lines.append(p12_b64)
    lines.append("")
    lines.append("PROFILE_BASE64")
    lines.append(prof_b64)
    lines.append("")

    with open(out, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines))

    print("描述文件名：%s" % name)
    print("Team ID：%s" % team)
    print("Bundle ID：%s" % bundle)
    print("类型：%s" % kind)
    print("到期：%s（剩 %d 天）" % (expire_s, days))
    print("")
    print("已生成：%s" % os.path.abspath(out))
    print("（里面 6 个值按顺序排好了，复制粘贴到 GitHub Secrets 即可）")

    if days and days < 0:
        print("")
        print("!! 这份描述文件已经过期了，需要去 Apple 后台重新生成")
    if wildcard:
        print("")
        print("提示：通配符证书，Bundle ID 可以随便定（比如 com.xiaoyu.filmplayer）")

    # 和工程默认 Bundle ID 对照
    proj = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "XiaoyuFilm.xcodeproj", "project.pbxproj")
    if os.path.isfile(proj):
        txt = open(proj, encoding="utf-8").read()
        m = re.search(r"PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);", txt)
        cur = m.group(1).strip().strip('"') if m else ""
        if cur and not wildcard and cur != bundle:
            print("")
            print("注意：工程默认 Bundle ID 是 %s，证书里是 %s" % (cur, bundle))
            print("     出包时用证书里那个（脚本第四个参数 / Secret 的 BUNDLE_ID 已经填好了）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
