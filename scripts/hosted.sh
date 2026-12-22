#!/bin/bash
# 音羽托管包。程序与独立版完全相同，只多出音羽标记和设置清单，不依赖音羽仓库。
# 由 release.sh 在 release.conf 之后引入；也可单独运行：bash scripts/hosted.sh 输出目录
hosted_app() {
    local source="$1" target="$2" info="$2/Contents/Info.plist"
    ditto "$source" "$target"
    plutil -insert OtohaHostProtocol -integer 2 "$info"
    if [[ "$name" == BarFold ]]; then plutil -insert OtohaNativeStatusItem -bool true "$info"; fi
    python3 -m json.tool Resources/OtohaSettings.json >/dev/null
    cp Resources/OtohaSettings.json "$target/Contents/Resources/"
    # 只重签外层，内嵌组件保留原有签名。
    codesign --force --sign "$identity" "$target"
    hosted_check "$target"
}
hosted_check() {
    local info="$1/Contents/Info.plist" key
    codesign --verify --deep --strict "-R=identifier \"$bundle_id\" and certificate leaf = H\"$identity\"" "$1"
    for key in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion SUPublicEDKey; do
        [[ "$(plutil -extract "$key" raw "$info")" == "$(plutil -extract "$key" raw "$plist")" ]] || return 1
    done
    [[ "$(plutil -extract OtohaHostProtocol raw "$info")" == 2 ]] || return 1
    if [[ "$name" == BarFold ]]; then
        [[ "$(plutil -extract OtohaNativeStatusItem raw "$info")" == true ]] || return 1
    fi
    cmp -s Resources/OtohaSettings.json "$1/Contents/Resources/OtohaSettings.json" || {
        echo "托管包缺少设置清单，或与源码不一致。" >&2; return 1;
    }
}
hosted_archive() (
    set -euo pipefail
    file="$out/Otoha-$name-$version.zip"
    stage=$(mktemp -d "$out/.hosted.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    if [[ "$1" == package ]]; then
        hosted_app "$app" "$stage/$name.app"
        ditto -c -k --norsrc --keepParent "$stage/$name.app" "$stage/$name.zip"
        "$bin/sign_update" --account "$account" -p "$stage/$name.zip" > "$stage/$name.zip.sig"
        mv -f "$stage/$name.zip" "$file"
        mv -f "$stage/$name.zip.sig" "$file.sig"
    fi
    "$bin/sign_update" --account "$account" --verify "$file" "$(cat "$file.sig")"
    ditto -x -k "$file" "$stage/unpacked"
    hosted_check "$stage/unpacked/$name.app"
)
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -euo pipefail
    [[ $# == 1 ]] || { echo '用法：bash scripts/hosted.sh 输出目录' >&2; exit 2; }
    mkdir -p "$1"
    target=$(cd "$1" && pwd)
    cd "$(dirname "$0")/.."
    source scripts/release.conf
    version=$(plutil -extract CFBundleShortVersionString raw "$plist")
    "${build_command[@]}"
    stage=$(mktemp -d "$target/.hosted.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    hosted_app "$app" "$stage/$name.app"
    ditto -c -k --norsrc --keepParent "$stage/$name.app" "$stage/$name.zip"
    mv -f "$stage/$name.zip" "$target/$name-$version.zip"
    echo "已生成 $target/$name-$version.zip"
fi
