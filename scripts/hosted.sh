# Sourced after release.conf. Build the host adapter in an isolated copy of this checkout.
hosted_archive() (
    set -euo pipefail
    local host="${OTOHA_PROJECT:-$PWD/../Misaka}" file="$out/Otoha-$name-$version.zip" stage key info target
    stage=$(mktemp -d "$PWD/$name-hosted.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    if [[ "$1" == package ]]; then
        OTOHA_PROJECTS="$(dirname "$PWD")" OTOHA_BUILD_DIR="$stage" bash "$host/Tools/prepare-tools.sh" "$name"
        target="$stage/ToolArchives/$name-$version.zip"
    else
        target="$file"
        "$bin/sign_update" --account "$account" --verify "$file" "$(cat "$file.sig")"
    fi
    ditto -x -k "$target" "$stage/unpacked"
    codesign --verify --deep --strict "-R=$requirement" "$stage/unpacked/$name.app"
    info="$stage/unpacked/$name.app/Contents/Info.plist"
    for key in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion SUPublicEDKey; do
        [[ "$(plutil -extract "$key" raw "$info")" == "$(plutil -extract "$key" raw "$plist")" ]] || exit 1
    done
    [[ "$(plutil -extract OtohaHostProtocol raw "$info")" == 2 ]] || exit 1
    if [[ "$name" == BarFold ]]; then
        [[ "$(plutil -extract OtohaNativeStatusItem raw "$info")" == true ]] || exit 1
    fi
    if [[ "$1" == package ]]; then
        "$bin/sign_update" --account "$account" -p "$target" > "$target.sig"
        "$bin/sign_update" --account "$account" --verify "$target" "$(cat "$target.sig")"
        mv "$target" "$file"
        mv "$target.sig" "$file.sig"
    fi
)
