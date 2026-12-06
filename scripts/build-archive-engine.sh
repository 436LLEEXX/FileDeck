#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
build_root="${1:-$(mktemp -d /tmp/filedeck-archive.XXXXXX)}"
cmake_command="${CMAKE_COMMAND:-cmake}"
mkdir -p "$build_root"
build_root="$(cd "$build_root" && pwd)"

fetch_source() {
    local project="$1" version="$2" name="$3"
    if [[ ! -d "$build_root/$name-$version" ]]; then
        curl --fail --silent --show-error --location --retry 2 --max-time 90 \
            "https://codeload.github.com/$project/tar.gz/refs/tags/v$version" |
            tar -xzf - -C "$build_root"
    fi
}

fetch_source libarchive/libarchive 3.8.11 libarchive
fetch_source tukaani-project/xz 5.8.4 xz
fetch_source meta/zstd 1.5.7 zstd

build_slice() {
    local sdk="$1" arch="$2" slice sysroot prefix target
    slice="$build_root/$sdk-$arch"
    sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
    prefix="$slice/install"
    target="$slice/libFileDeckArchive.a"
    local options=(
        "-DCMAKE_SYSTEM_NAME=iOS"
        "-DCMAKE_OSX_SYSROOT=$sysroot"
        "-DCMAKE_OSX_ARCHITECTURES=$arch"
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=18.0"
        "-DCMAKE_BUILD_TYPE=Release"
        "-DCMAKE_INSTALL_PREFIX=$prefix"
        "-DBUILD_SHARED_LIBS=OFF"
    )

    "$cmake_command" -S "$build_root/xz-5.8.4" -B "$slice/xz" "${options[@]}" \
        -DBUILD_TESTING=OFF -DXZ_NLS=OFF -DXZ_DOC=OFF \
        -DXZ_TOOL_XZ=OFF -DXZ_TOOL_XZDEC=OFF -DXZ_TOOL_LZMADEC=OFF -DXZ_TOOL_LZMAINFO=OFF
    "$cmake_command" --build "$slice/xz" --target liblzma --parallel 4
    "$cmake_command" --install "$slice/xz"

    "$cmake_command" -S "$build_root/zstd-1.5.7/build/cmake" -B "$slice/zstd" "${options[@]}" \
        -DZSTD_BUILD_PROGRAMS=OFF -DZSTD_BUILD_TESTS=OFF -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_STATIC=ON
    "$cmake_command" --build "$slice/zstd" --target libzstd_static --parallel 4
    "$cmake_command" --install "$slice/zstd"

    "$cmake_command" -S "$build_root/libarchive-3.8.11" -B "$slice/archive" "${options[@]}" \
        -DCMAKE_C_FLAGS= \
        "-DCMAKE_PREFIX_PATH=$prefix" "-DLIBLZMA_INCLUDE_DIR=$prefix/include" \
        "-DLIBLZMA_LIBRARY=$prefix/lib/liblzma.a" \
        "-DZSTD_INCLUDE_DIR=$prefix/include" "-DZSTD_LIBRARY=$prefix/lib/libzstd.a" \
        "-DZLIB_INCLUDE_DIR=$sysroot/usr/include" "-DZLIB_LIBRARY=$sysroot/usr/lib/libz.tbd" \
        "-DBZIP2_INCLUDE_DIR=$sysroot/usr/include" "-DBZIP2_LIBRARIES=$sysroot/usr/lib/libbz2.tbd" \
        "-DLIBXML2_INCLUDE_DIR=$sysroot/usr/include/libxml2" "-DLIBXML2_LIBRARY=$sysroot/usr/lib/libxml2.tbd" \
        -DENABLE_TEST=OFF -DENABLE_TAR=OFF -DENABLE_CPIO=OFF -DENABLE_CAT=OFF -DENABLE_UNZIP=OFF \
        -DENABLE_OPENSSL=OFF -DENABLE_LIBB2=OFF -DENABLE_LZ4=OFF -DENABLE_EXPAT=OFF \
        -DENABLE_PCREPOSIX=OFF -DENABLE_PCRE2POSIX=OFF -DENABLE_ACL=OFF -DENABLE_XATTR=OFF
    "$cmake_command" --build "$slice/archive" --target archive_static --parallel 4

    for feature in HAVE_LIBLZMA HAVE_LIBZSTD HAVE_LIBZ HAVE_LIBBZ2; do
        grep -Eq "^#define $feature 1" "$slice/archive/config.h"
    done
    # VLC carries a different libarchive. Give the FileDeck copy its own C symbols
    # so neither library can accidentally bind to the other's archive implementation.
    xcrun nm -gUj "$slice/archive/libarchive/libarchive.a" 2>/dev/null |
        awk '/^_[A-Za-z_][A-Za-z0-9_]*$/ { name=substr($0,2); print "#define " name " fd_" name }' |
        LC_ALL=C sort -u > "$slice/archive-symbols.h"
    test -s "$slice/archive-symbols.h"
    "$cmake_command" -S "$build_root/libarchive-3.8.11" -B "$slice/archive" \
        "-DCMAKE_C_FLAGS=-include $slice/archive-symbols.h"
    "$cmake_command" --build "$slice/archive" --target archive_static --parallel 4

    xcrun libtool -static -o "$target" "$slice/archive/libarchive/libarchive.a" \
        "$prefix/lib/liblzma.a" "$prefix/lib/libzstd.a"
}

if [[ -n "${FILEDECK_ARCHIVE_SLICE:-}" ]]; then
    build_slice "$2" "$3"
    exit
fi

# Independent SDK slices, with separate CMake caches and install prefixes.
pids=()
for pair in iphoneos:arm64 iphonesimulator:arm64 iphonesimulator:x86_64; do
    sdk="${pair%:*}"
    arch="${pair#*:}"
    FILEDECK_ARCHIVE_SLICE=1 "$0" "$build_root" "$sdk" "$arch" > "$build_root/$sdk-$arch.log" 2>&1 &
    pids+=("$!")
done
failed=0
for pid in "${pids[@]}"; do
    wait "$pid" || failed=1
done
if (( failed )); then
    printf 'Archive engine build failed. See %s/*-*.log\n' "$build_root" >&2
    exit 1
fi

mkdir -p "$build_root/simulator"
xcrun lipo -create "$build_root/iphonesimulator-arm64/libFileDeckArchive.a" \
    "$build_root/iphonesimulator-x86_64/libFileDeckArchive.a" -output "$build_root/simulator/libFileDeckArchive.a"
bundle_dir="$(mktemp -d "$build_root/package.XXXXXX")"
bundle="$bundle_dir/FileDeckArchive.xcframework"
xcodebuild -create-xcframework \
    -library "$build_root/iphoneos-arm64/libFileDeckArchive.a" \
    -library "$build_root/simulator/libFileDeckArchive.a" -output "$bundle"
mkdir -p "$project_dir/vendor/Archive"
ditto "$bundle" "$project_dir/vendor/Archive/FileDeckArchive.xcframework"

cp "$build_root/libarchive-3.8.11/COPYING" "$project_dir/vendor/Archive/libarchive-LICENSE.txt"
cp "$build_root/xz-5.8.4/COPYING.0BSD" "$project_dir/vendor/Archive/xz-LICENSE.txt"
cp "$build_root/zstd-1.5.7/LICENSE" "$project_dir/vendor/Archive/zstd-LICENSE.txt"
