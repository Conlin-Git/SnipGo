#!/bin/bash
# 源模板由 MacRelease 管理。默认只在本地打包，只有 publish 会上传。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/release.conf
action=${1:-package}
case "$action" in
    package|verify|publish) ;;
    --dmg-only) action=publish; set -- publish --dmg-only ;;
    *) echo "用法：scripts/release.sh [package|verify|publish [说明文件|--dmg-only]]" >&2; exit 2 ;;
esac
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "版本号无效" >&2; exit 1; }
tag="v$version"
bin="${SPARKLE_BIN:-$HOME/Library/Developer/Sparkle/bin}"
expected_key=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$plist")
[[ -n "$expected_key" && "$("$bin/generate_keys" --account "$account" -p)" == "$expected_key" ]] || {
    echo "Sparkle 公钥与钥匙串不匹配，停止发版。" >&2; exit 1;
}
[[ "$identity" =~ ^[a-fA-F0-9]{40}$ ]] || exit 2
requirement="identifier \"$bundle_id\" and certificate leaf = H\"$identity\""
verify_app() {
    local path="$1" key
    codesign --verify --deep --strict "-R=$requirement" "$path"
    # Swift 的调试映射可能包含本机用户名。仅检查真实文件，不跟随外部链接。
    python3 - "$path" "$PWD" <<'PYTHON'
from pathlib import Path
import sys
patterns = [value.encode() for value in (str(Path.home()) + "/", sys.argv[2] + "/",
                                         "-----BEGIN PRIVATE KEY-----", "-----BEGIN RSA PRIVATE KEY-----")]
for path in Path(sys.argv[1]).rglob("*"):
    if not path.is_symlink() and path.is_file():
        data = path.read_bytes()
        if any(pattern in data for pattern in patterns):
            raise SystemExit(f"{path.name} 含本机绝对路径或私钥标记，已停止打包。")
PYTHON
    for key in CFBundleShortVersionString CFBundleVersion SUPublicEDKey CFBundleIdentifier; do
        [[ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$path/Contents/Info.plist")" == "$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist")" ]] || {
            echo "应用与源码的 $key 不匹配。" >&2; exit 1;
        }
    done
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == "$bundle_id" ]] || exit 1
}
dmg_only=false
if [[ "$action" == publish ]]; then
    [[ -z "$(git status --porcelain)" ]] || { echo "请先提交工作区改动。" >&2; exit 1; }
    git fetch -q origin
    head=$(git rev-parse HEAD)
    [[ "$head" == "$(git rev-parse '@{u}')" ]] || { echo "当前提交未同步远端。" >&2; exit 1; }
    if [[ "${2:-}" == --dmg-only ]]; then
        dmg_only=true
        gh release view "$tag" --repo "$repo" >/dev/null
    elif gh release view "$tag" --repo "$repo" >/dev/null 2>&1; then
        echo "$tag 已存在，请更新版本号。" >&2; exit 1
    fi
fi
mkdir -p "$out"
work=$(mktemp -d "$out/.package.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
if [[ "$action" != verify ]]; then
    "${build_command[@]}"
    verify_app "$app"
fi
assets=()
finish_archive() {
    local file="$1" sig
    if [[ "$action" != verify ]]; then
        sig=$("$bin/sign_update" --account "$account" -p "$work/$file")
        "$bin/sign_update" --account "$account" --verify "$work/$file" "$sig"
        printf '%s\n' "$sig" > "$work/$file.sig"
        mv -f "$work/$file" "$out/$file"
        mv -f "$work/$file.sig" "$out/$file.sig"
    fi
    "$bin/sign_update" --account "$account" --verify "$out/$file" "$(cat "$out/$file.sig")"
    assets+=("$out/$file" "$out/$file.sig")
}
if [[ -n "$zip" ]] && ! $dmg_only; then
    file=${zip//VERSION/$version}
    if [[ "$action" != verify ]]; then
        ditto -c -k --norsrc --keepParent "$app" "$work/$file"
    fi
    finish_archive "$file"
    ditto -x -k "$out/$file" "$work/unpacked"
    verify_app "$work/unpacked/${app##*/}"
fi
if [[ -n "$dmg" ]]; then
    file=${dmg//VERSION/$version}
    if [[ "$action" != verify ]]; then
        mkdir "$work/root"
        ditto "$app" "$work/root/${app##*/}"
        verify_app "$work/root/${app##*/}"
        ln -s /Applications "$work/root/Applications"
        hdiutil create -quiet -volname "$name $version" -srcfolder "$work/root" -format UDZO "$work/$file"
        codesign --force --sign "$identity" --identifier "$bundle_id.dmg" "$work/$file"
    fi
    finish_archive "$file"
    codesign --verify --strict "-R=identifier \"$bundle_id.dmg\" and certificate leaf = H\"$identity\"" "$out/$file"
    hdiutil verify -quiet "$out/$file"
fi
if [[ "${otoha:-0}" == 1 ]] && ! $dmg_only; then
    source scripts/hosted.sh
    if [[ "$action" == verify ]]; then hosted_archive verify; else hosted_archive package; fi
    assets+=("$out/Otoha-$name-$version.zip" "$out/Otoha-$name-$version.zip.sig")
fi
[[ ${#assets[@]} -gt 0 ]] || exit 2
printf '已校验 %s\n' "${assets[@]}"
if [[ "$action" == publish ]]; then
    [[ -z "$(git status --porcelain)" && "$(git rev-parse HEAD)" == "$head" ]] || exit 1
    if $dmg_only; then
        gh release upload "$tag" "${assets[@]}" --repo "$repo" --clobber
    else
        notes=(--generate-notes)
        if [[ -n "${2:-}" ]]; then notes=(--notes-file "$2"); fi
        gh release create "$tag" "${assets[@]}" --repo "$repo" --target "$head" --title "$name $version" "${notes[@]}"
    fi
fi
