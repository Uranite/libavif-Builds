#!/usr/bin/env bash
set -euo pipefail

: "${NAME:?}" "${ARCH_FLAGS:?}" "${PLATFORM_LABEL:?}" "${BASE_OPT:?}" "${LINK_OPT:?}"

shopt -s nullglob

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source_dir="$root_dir/source"
work_root="${RUNNER_TEMP:-/tmp}/libavif-pgo"
work="$work_root/$NAME"
gen_dir="$work/gen"
use_dir="$work/use"
pgo_dir="$work/pgo"
profdata="$pgo_dir/default.profdata"
out_dir="$work_root/out/$PLATFORM_LABEL/$NAME"
images="${PGO_IMAGES:-$work_root/images}"
preset="4"

export CC="${CC:-clang}"
export CXX="${CXX:-clang++}"

cmake_args=(
    -G Ninja
    -S "$source_dir"
    -DCMAKE_BUILD_TYPE=Release
    -DBUILD_SHARED_LIBS=OFF
    -DCMAKE_C_COMPILER="$CC"
    -DCMAKE_CXX_COMPILER="$CXX"
    -DAVIF_BUILD_APPS=ON
    -DAVIF_BUILD_EXAMPLES=OFF
    -DAVIF_BUILD_TESTS=OFF
    -DAVIF_CODEC_AOM=LOCAL
    -DAVIF_CODEC_DAV1D=LOCAL
    -DAVIF_CODEC_SVT=LOCAL
    -DAVIF_JPEG=LOCAL
    -DAVIF_ZLIBPNG=LOCAL
    -DAVIF_LIBYUV=LOCAL
    -DAVIF_LIBSHARPYUV=LOCAL
    -DAVIF_LIBXML2=LOCAL
    -DAVIF_ARGPARSE=LOCAL
)

require_toolchain() {
    local version
    command -v clang
    clang --version | head -n 1
    llvm-profdata --version | head -n 1
    command -v ld.lld || command -v ld64.lld
    cmake --version | head -n 1
    ninja --version
    version="$(clang -dumpversion)"
    if [ "${version%%.*}" -lt 23 ]; then
        echo "::error::clang 23 or newer is required, found $version" >&2
        exit 1
    fi
}

ensure_images() {
    local existing tmp
    existing=("$images"/*.png)
    if [ ${#existing[@]} -gt 0 ]; then
        echo "using ${#existing[@]} cached training images"
        return
    fi
    rm -rf "$images"
    mkdir -p "$images"
    tmp="$(mktemp -d)"
    git clone --depth 1 --filter=blob:none --sparse \
        https://github.com/MohamedBakrAli/Kodak-Lossless-True-Color-Image-Suite.git "$tmp"
    git -C "$tmp" sparse-checkout set PhotoCD_PCD0992
    cp "$tmp"/PhotoCD_PCD0992/*.png "$images/"
    rm -rf "$tmp"
    echo "fetched $(ls "$images" | wc -l) training images"
}

build_stage() {
    local dir="$1"
    local cflags="$2"
    local ldflags="$3"
    shift 3
    export CFLAGS="$cflags" CXXFLAGS="$cflags" LDFLAGS="$ldflags"
    local ar_args=()
    if [ -n "${CMAKE_AR:-}" ]; then ar_args+=("-DCMAKE_AR=$CMAKE_AR"); fi
    if [ -n "${CMAKE_RANLIB:-}" ]; then ar_args+=("-DCMAKE_RANLIB=$CMAKE_RANLIB"); fi
    cmake "${cmake_args[@]}" "${ar_args[@]}" -B "$dir" \
        "-DCMAKE_C_FLAGS=$cflags" \
        "-DCMAKE_CXX_FLAGS=$cflags" \
        "-DCMAKE_EXE_LINKER_FLAGS=$ldflags"
    ninja -C "$dir" "$@"
}

probe() {
    local rc=0
    "$@" >/dev/null 2>&1 || rc=$?
    case "$rc" in
        0) return 0 ;;
        132 | 4) return 2 ;;
        *) return 1 ;;
    esac
}

run_training() {
    local rc=0
    "$@" || rc=$?
    if [ "$rc" -eq 132 ] || [ "$rc" -eq 4 ]; then
        echo "::warning::runner CPU cannot execute '$NAME'; skipping this variant"
        if [ -n "${GITHUB_OUTPUT:-}" ]; then
            echo "skipped=true" >> "$GITHUB_OUTPUT"
        fi
        exit 77
    fi
    return "$rc"
}

train_profile() {
    local img stem
    local imgs=("$images"/*.png)
    if [ ${#imgs[@]} -eq 0 ]; then
        echo "no PNG training images found in $images" >&2
        exit 1
    fi
    rm -rf "$pgo_dir" "$work/train"
    mkdir -p "$pgo_dir" "$work/train"
    export LLVM_PROFILE_FILE="$pgo_dir/%p.profraw"
    echo "profiling $NAME on ${#imgs[@]} images with preset $preset"
    for img in "${imgs[@]}"; do
        stem="$work/train/$(basename "${img%.png}")"
        run_training "$gen_dir/avifenc" -c svt -s "$preset" -q 60 -y 444 -d 10 "$img" "$stem-svt-444.avif"
        run_training "$gen_dir/avifenc" -c aom -s 6 -q 60 -y 444 -d 10 "$img" "$stem-aom-444.avif"
        run_training "$gen_dir/avifdec" "$stem-svt-444.avif" "$stem-svt-444.png"
        run_training "$gen_dir/avifdec" "$stem-aom-444.avif" "$stem-aom-444.png"
    done
    unset LLVM_PROFILE_FILE
    rm -rf "$work/train"

    local maps=("$pgo_dir"/*.profraw)
    if [ ${#maps[@]} -eq 0 ]; then
        echo "PGO training produced no profile data" >&2
        exit 1
    fi
    llvm-profdata merge --sparse -o "$profdata" "${maps[@]}"
}

smoke_test() {
    local img
    mkdir -p "$work/smoke"
    img="$(ls "$images"/*.png | head -n 1)"
    "$use_dir/avifenc" -c svt -s 10 -q 60 "$img" "$work/smoke/smoke.avif"
    "$use_dir/avifdec" "$work/smoke/smoke.avif" "$work/smoke/smoke.png"
    rm -rf "$work/smoke"
}

package() {
    rm -rf "$out_dir"
    mkdir -p "$out_dir"
    install -m 755 "$use_dir/avifenc" "$use_dir/avifdec" "$use_dir/avifgainmaputil" "$out_dir/"
    {
        echo "variant: $NAME"
        echo "platform: $PLATFORM_LABEL"
        echo "source: ${SOURCE:-unknown}"
        echo "aom: ${AOM_PIN:-unknown}"
        echo "svt: ${SVT_PIN:-unknown}"
        echo "arch_flags: $ARCH_FLAGS"
        echo "compiler: $(clang --version | head -n 1)"
    } > "$out_dir/BUILD-INFO.txt"
    tar -C "$out_dir" -cJf "$out_dir/${PLATFORM_LABEL}_${NAME}.tar.xz" avifenc avifdec avifgainmaputil BUILD-INFO.txt
    ls -l "$out_dir"
}

require_toolchain
ensure_images

gen_pgo="-fprofile-generate=$pgo_dir"
mkdir -p "$pgo_dir"
build_stage "$gen_dir" "$ARCH_FLAGS $BASE_OPT $gen_pgo -ftemporal-profile" "$LINK_OPT $gen_pgo" avifenc avifdec

rc=0
probe "$gen_dir/avifenc" --version || rc=$?
if [ "$rc" -eq 2 ]; then
    echo "::warning::runner CPU cannot execute '$NAME'; skipping this variant"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
        echo "skipped=true" >> "$GITHUB_OUTPUT"
    fi
    exit 77
fi
if [ "$rc" -ne 0 ]; then
    echo "instrumented avifenc for '$NAME' failed to run (exit $rc)" >&2
    exit 1
fi

train_profile

build_stage "$use_dir" \
    "$ARCH_FLAGS $BASE_OPT -fprofile-use=$profdata -fvisibility=hidden -fvisibility-inlines-hidden -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date -Wno-profile-instr-missing" \
    "$LINK_OPT -fprofile-use=$profdata -fvisibility=hidden -fvisibility-inlines-hidden" \
    avifenc avifdec avifgainmaputil

rc=0
probe "$use_dir/avifenc" --version || rc=$?
if [ "$rc" -ne 0 ]; then
    echo "final avifenc for '$NAME' failed to run (exit $rc)" >&2
    exit 1
fi
smoke_test

package
