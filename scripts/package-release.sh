#!/bin/bash
# 从当前提交构建并打包发布用的三个文件，放在 dist/ 下，全部上传到 GitHub release：
#   Lockgate-<版本>-macOS-universal.dmg、SHA256SUMS.txt、appcast.xml
# 应用里的「检查更新」读取最新 release 的 appcast.xml，漏传会让所有用户检查更新失败。
#
# 用法：scripts/package-release.sh <更新说明.txt>
#   更新说明是纯文本，显示在应用的更新卡片里，写几行要点即可。可以放在 dist/ 下，那里不受版本管理。
# 签名私钥在登录钥匙串里（账户名 lockgate）。设置 LOCKGATE_UPDATE_KEY_FILE 可改用导出的私钥文件。
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
NOTES="${1:?用法：scripts/package-release.sh <更新说明.txt>}"
[ -s "$NOTES" ] || { echo "更新说明为空或不存在：$NOTES" >&2; exit 1; }
APP="dist/Lockgate.app"
PLIST="$APP/Contents/Info.plist"
SIGN_UPDATE=".build/lockgate-arm64/artifacts/sparkle/Sparkle/bin/sign_update"
fail() { echo "$1" >&2; exit 1; }

# 以下几种情况打出来的包用户收不到，或与标签对应的源码不一致，构建前就拒绝。
[ -z "$(git status --porcelain)" ] || fail "有未提交的改动，请先提交（更新说明可以放在 dist/ 下）。"
VERSION="$(plutil -extract CFBundleShortVersionString raw packaging/Info.plist)"
BUILD="$(plutil -extract CFBundleVersion raw packaging/Info.plist)"
for TAG in $(git tag --list 'v*'); do
    if [ "$TAG" = "v$VERSION" ]; then
        [ "$(git rev-parse "$TAG^{commit}")" = "$(git rev-parse HEAD)" ] || fail "标签 $TAG 指向别的提交，请先增大版本号。"
        continue
    fi
    TAG_BUILD="$(git show "$TAG:packaging/Info.plist" | plutil -extract CFBundleVersion raw -)"
    [ "$BUILD" -gt "$TAG_BUILD" ] || fail "构建号 $BUILD 没有大于 $TAG 的 ${TAG_BUILD}，用户会被告知已是最新版本。请增大 CFBundleVersion。"
done
DMG="dist/Lockgate-$VERSION-macOS-universal.dmg"
FEED="$(plutil -extract SUFeedURL raw packaging/Info.plist)"
PUBLISHED="${FEED%/latest/download/appcast.xml}/download/v$VERSION/$(basename "$DMG")"
STATUS="$(curl -sSIL -o /dev/null -w '%{http_code}' --max-time 20 "$PUBLISHED")" || fail "无法确认 v$VERSION 是否已经发布，请检查网络后重试。"
case "$STATUS" in
    404) ;;
    200) fail "v$VERSION 已经发布过，请先增大版本号。" ;;
    *) fail "无法确认 v$VERSION 是否已经发布（HTTP ${STATUS}），请稍后重试。" ;;
esac

bash scripts/build-app.sh
codesign --verify --deep --strict "$APP"
WORK="$(mktemp -d "$PROJECT_DIR/dist/.lockgate-release.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/disk"
ditto "$APP" "$WORK/disk/Lockgate.app"
ln -s /Applications "$WORK/disk/Applications"
hdiutil create -quiet -volname "Lockgate $VERSION" -srcfolder "$WORK/disk" -fs HFS+ -format UDZO "$WORK/release.dmg"
hdiutil verify -quiet "$WORK/release.dmg"

if [ -n "${LOCKGATE_UPDATE_KEY_FILE:-}" ]; then
    KEY=(--ed-key-file "$LOCKGATE_UPDATE_KEY_FILE")
else
    KEY=(--account lockgate)
fi
SIGNATURE="$("$SIGN_UPDATE" "${KEY[@]}" -p "$WORK/release.dmg")"
python3 - "$PLIST" "$NOTES" "$WORK/release.dmg" "$(basename "$DMG")" "$SIGNATURE" "$WORK/appcast.xml" <<'PY'
import os, pathlib, plistlib, sys
from email.utils import formatdate
from xml.sax.saxutils import escape, quoteattr
plist, notes, dmg, name, signature, output = sys.argv[1:]
info = plistlib.loads(pathlib.Path(plist).read_bytes())
version = info["CFBundleShortVersionString"]
# SUFeedURL 是 <仓库>/releases/latest/download/appcast.xml，安装包在同一仓库的对应标签下。
releases = info["SUFeedURL"].removesuffix("/latest/download/appcast.xml")
url = f"{releases}/download/v{version}/{name}"
pathlib.Path(output).write_text(f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Lockgate</title>
    <sparkle:bundleIdentifier>{escape(info["CFBundleIdentifier"])}</sparkle:bundleIdentifier>
    <item>
      <title>Lockgate {escape(version)}</title>
      <pubDate>{formatdate()}</pubDate>
      <sparkle:version>{escape(info["CFBundleVersion"])}</sparkle:version>
      <sparkle:shortVersionString>{escape(version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{escape(info["LSMinimumSystemVersion"])}</sparkle:minimumSystemVersion>
      <description sparkle:format="plain-text">{escape(pathlib.Path(notes).read_text().strip())}</description>
      <enclosure url={quoteattr(url)} length="{os.path.getsize(dmg)}" type="application/octet-stream" sparkle:edSignature={quoteattr(signature)}/>
    </item>
  </channel>
</rss>
""")
PY
# sign_update 遇到无效的 XML 也会正常退出，所以签名前后都要单独检查。
xmllint --nonet --noout "$WORK/appcast.xml" || fail "appcast.xml 无效，请检查更新说明里有没有特殊控制字符。"
"$SIGN_UPDATE" "${KEY[@]}" "$WORK/appcast.xml"
xmllint --nonet --noout "$WORK/appcast.xml"
"$SIGN_UPDATE" "${KEY[@]}" --verify "$WORK/appcast.xml"

# 用应用里的公钥核对：签名用错私钥时，装了旧版的用户会全部无法更新。
swift - "$PLIST" "$WORK/release.dmg" "$SIGNATURE" <<'SWIFT'
import CryptoKit
import Foundation
let arguments = CommandLine.arguments
let info = NSDictionary(contentsOf: URL(fileURLWithPath: arguments[1]))!
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: info["SUPublicEDKey"] as! String)!)
let archive = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
guard let signature = Data(base64Encoded: arguments[3]), key.isValidSignature(signature, for: archive) else {
    FileHandle.standardError.write(Data("签名与应用内的公钥不匹配，未生成发布文件。\n".utf8))
    exit(1)
}
SWIFT

mv "$WORK/release.dmg" "$DMG"
mv "$WORK/appcast.xml" dist/appcast.xml
(cd dist && shasum -a 256 "$(basename "$DMG")" > SHA256SUMS.txt)
printf '已生成，请全部上传到 release v%s：\n  %s\n  dist/SHA256SUMS.txt\n  dist/appcast.xml\n' "$VERSION" "$DMG"
