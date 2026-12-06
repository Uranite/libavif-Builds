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
