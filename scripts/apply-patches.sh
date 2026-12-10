#!/usr/bin/env bash
set -euo pipefail

source_dir="${1:?usage: apply-patches.sh <source-dir>}"
root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

shopt -s nullglob
patches=("$root_dir"/patches/*.patch)
if [ ${#patches[@]} -eq 0 ]; then
    echo "no patches to apply"
    exit 0
fi

for patch in "${patches[@]}"; do
    echo "applying $(basename "$patch")"
    git -C "$source_dir" apply --verbose "$patch"
done

pin_sha() {
    local value="$1" json_path="$2"
    if [ -z "$value" ]; then
        if ! command -v jq >/dev/null 2>&1; then
            echo "error: AOM_PIN/SVT_PIN are unset and jq is not available to read pin.json" >&2
            exit 1
        fi
        value="$(jq -r "$json_path // empty" "$root_dir/pin.json")"
    fi
    if [ -z "$value" ]; then
        echo "error: no pin found for $json_path" >&2
        exit 1
    fi
    printf '%s\n' "$value"
}

substitute_pin() {
    local file="$1" token="$2" value="$3" tmp
    if ! grep -qF "$token" "$file"; then
        echo "error: $token not found in $file" >&2
        exit 1
    fi
    tmp="$file.pin.$$"
    sed "s|$token|$value|g" "$file" >"$tmp"
    mv "$tmp" "$file"
}

aom_pin="$(pin_sha "${AOM_PIN:-}" '.deps.aom.sha')"
svt_pin="$(pin_sha "${SVT_PIN:-}" '.deps.svt.sha')"

substitute_pin "$source_dir/cmake/Modules/LocalAom.cmake" "@AOM_PIN@" "$aom_pin"
substitute_pin "$source_dir/cmake/Modules/LocalSvt.cmake" "@SVT_PIN@" "$svt_pin"
