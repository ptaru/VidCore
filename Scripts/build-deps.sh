#!/bin/bash
#
# build-deps.sh
# Builds all native static dependencies for macOS (universal arm64 + x86_64)
# and/or iOS (arm64 device, arm64 Simulator): FFmpeg, dav1d, the libass subtitle stack, libbluray,
# libudfread, and the Rust TrueHD/DTS:X decoder.
#
# Usage:
#   ./Scripts/build-deps.sh [--macos] [--ios] [--ios-simulator] [--ffmpeg] [--libass-only]
#                           [--bluray] [--truehd] [--yes]
#
#   With no platform flag, builds macOS and iOS (device). The iOS Simulator
#   is built only with --ios-simulator.
#   With no component flags, builds all components.
#
# Output:
#   Frameworks/FFmpeg/{macos,ios,ios-simulator}/{include,lib}
#   Frameworks/FFmpeg/licenses/
#   Frameworks/TrueHD/lib/{macos,ios,ios-simulator}/libvidcore_truehd.a
#

set -euo pipefail

FFMPEG_VERSION="9.1"
FFMPEG_SHA256="1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433"
DAV1D_VERSION="1.5.3"
DAV1D_SHA256="732010aa5ef461fa93355ed2c6c5fedb48ddc4b74e697eaabe8907eaeb943011"
FREETYPE_VERSION="2.14.1"
FREETYPE_SHA256="32427e8c471ac095853212a37aef816c60b42052d4d9e48230bab3bdf2936ccc"
FRIBIDI_VERSION="1.0.16"
FRIBIDI_SHA256="1b1cde5b235d40479e91be2f0e88a309e3214c8ab470ec8a2744d82a5a9ea05c"
HARFBUZZ_VERSION="12.3.2"
HARFBUZZ_SHA256="6f6db164359a2da5a84ef826615b448b33e6306067ad829d85d5b0bf936f1bb8"
LIBUNIBREAK_VERSION="6.1"
LIBUNIBREAK_SHA256="cc4de0099cf7ff05005ceabff4afed4c582a736abc38033e70fdac86335ce93f"
LIBASS_VERSION="0.17.4"
LIBASS_SHA256="78f1179b838d025e9c26e8fef33f8092f65611444ffa1bfc0cfac6a33511a05a"
BLURAY_VERSION="1.5.0"
BLURAY_SHA256="f676408e91a5d321abf8b8d4dfdae36205c297dab5c54c3ec519639025f474a2"
UDFREAD_VERSION="1.2.0"
UDFREAD_SHA256="bb477cbd4cfbfc7787d9d05b71ee5e70430f5cfebf1297497f7e83547958050f"

BUILD_MACOS=0
BUILD_IOS=0
BUILD_IOS_SIM=0
BUILD_FFMPEG=0
BUILD_LIBASS_ONLY=0
BUILD_BLURAY=0
BUILD_TRUEHD=0
AUTO_CLEAN=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$ROOT_DIR/build-deps"
FFMPEG_OUTPUT="$ROOT_DIR/Frameworks/FFmpeg"
TRUEHD_DIR="$ROOT_DIR/Frameworks/TrueHD"
MACOS_ARCHS=("arm64" "x86_64")

MACOS_MIN_VERSION="14.0"
IOS_MIN_VERSION="26.0"
JOBS="$(getconf _NPROCESSORS_ONLN)"

# iOS-family helpers: platform is "ios" (device) or "ios-simulator".
is_ios_platform() { [ "$1" = "ios" ] || [ "$1" = "ios-simulator" ]; }
ios_sdk_path() {
    if [ "$1" = "ios-simulator" ]; then
        xcrun -sdk iphonesimulator --show-sdk-path
    else
        xcrun -sdk iphoneos --show-sdk-path
    fi
}
ios_target_triple() {
    if [ "$1" = "ios-simulator" ]; then
        echo "arm64-apple-ios${IOS_MIN_VERSION}-simulator"
    else
        echo "arm64-apple-ios${IOS_MIN_VERSION}"
    fi
}

FFMPEG_LIBS=(libavcodec libavformat libavutil libswresample libswscale)
SUBTITLE_LIBS=(libfreetype libfribidi libharfbuzz libunibreak libass)

fetch_tarball() {
    local dir=$1
    local url=$2
    local sha256=$3
    local archive="${dir}.tar"

    if [ -d "$dir" ]; then
        echo "$dir source already exists, skipping."
        return
    fi

    echo "Downloading $dir..."
    curl -fLsS --retry 2 -o "$archive" "$url"
    printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 -c -
    tar xf "$archive"
    rm "$archive"
}

check_dependencies() {
    echo "Checking dependencies..."

    local missing=()
    if [ "$BUILD_FFMPEG" -eq 1 ] || [ "$BUILD_LIBASS_ONLY" -eq 1 ] || [ "$BUILD_BLURAY" -eq 1 ]; then
        command -v curl >/dev/null 2>&1 || missing+=("curl")
        command -v shasum >/dev/null 2>&1 || missing+=("shasum")
        command -v meson >/dev/null 2>&1 || missing+=("meson (brew install meson)")
        command -v ninja >/dev/null 2>&1 || missing+=("ninja (brew install ninja)")
        command -v pkg-config >/dev/null 2>&1 || missing+=("pkg-config (brew install pkg-config)")
    fi
    if [ "$BUILD_FFMPEG" -eq 1 ] || [ "$BUILD_LIBASS_ONLY" -eq 1 ]; then
        command -v make >/dev/null 2>&1 || missing+=("make")
        if [ "$BUILD_MACOS" -eq 1 ] && [ "$BUILD_FFMPEG" -eq 1 ]; then
            command -v nasm >/dev/null 2>&1 || missing+=("nasm (brew install nasm)")
        fi
    fi
    if [ "$BUILD_TRUEHD" -eq 1 ]; then
        command -v cargo >/dev/null 2>&1 || missing+=("cargo (rustup or brew install rust)")
    fi

    if [ ${#missing[@]} -ne 0 ]; then
        echo "ERROR: Missing required tools:"
        printf '  - %s\n' "${missing[@]}"
        echo ""
        echo "Install with: brew install nasm meson ninja pkg-config"
        exit 1
    fi

    echo "All dependencies found."
}

write_meson_cross_file() {
    local platform=$1
    local arch=$2
    local cross_file=$3
    local cpu_family="aarch64"
    if [ "$arch" = "x86_64" ]; then
        cpu_family="x86_64"
    fi

    if is_ios_platform "$platform"; then
        local sdk triple
        sdk="$(ios_sdk_path "$platform")"
        triple="$(ios_target_triple "$platform")"
        cat > "$cross_file" << EOF
[binaries]
c = ['clang', '-target', '${triple}', '-isysroot', '${sdk}']
cpp = ['clang++', '-target', '${triple}', '-isysroot', '${sdk}']
ar = 'ar'
strip = 'strip'
pkg-config = 'pkg-config'

[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'

[properties]
needs_exe_wrapper = true
EOF
    else
        cat > "$cross_file" << EOF
[binaries]
c = 'clang'
cpp = 'clang++'
ar = 'ar'
strip = 'strip'
pkg-config = 'pkg-config'

[built-in options]
c_args = ['-arch', '${arch}', '-mmacosx-version-min=${MACOS_MIN_VERSION}']
cpp_args = ['-arch', '${arch}', '-mmacosx-version-min=${MACOS_MIN_VERSION}']
c_link_args = ['-arch', '${arch}', '-mmacosx-version-min=${MACOS_MIN_VERSION}']
cpp_link_args = ['-arch', '${arch}', '-mmacosx-version-min=${MACOS_MIN_VERSION}']

[host_machine]
system = 'darwin'
cpu_family = '${cpu_family}'
cpu = '${arch}'
endian = 'little'
EOF
    fi
}

target_cflags() {
    local platform=$1
    local arch=$2
    if is_ios_platform "$platform"; then
        echo "-target $(ios_target_triple "$platform") -isysroot $(ios_sdk_path "$platform")"
    else
        echo "-arch ${arch} -mmacosx-version-min=${MACOS_MIN_VERSION}"
    fi
}

target_host_arg() {
    local arch=$1
    if [ "$arch" = "arm64" ]; then
        echo "--host=aarch64-apple-darwin"
    else
        echo "--host=x86_64-apple-darwin"
    fi
}

lipo_universal() {
    local arm64_lib=$1
    local x86_64_lib=$2
    local dest=$3
    lipo -create "$arm64_lib" "$x86_64_lib" -output "$dest"
    case "$(lipo -archs "$dest")" in
        'x86_64 arm64'|'arm64 x86_64') ;;
        *) echo "ERROR: $(basename "$dest") must contain arm64 and x86_64 slices" >&2; return 1 ;;
    esac
}

# --- FFmpeg + dav1d + libass stack ---

download_ffmpeg_sources() {
    mkdir -p "$BUILD_DIR"
    cd "$BUILD_DIR"

    if [ "$BUILD_FFMPEG" -eq 1 ]; then
        fetch_tarball "ffmpeg-$FFMPEG_VERSION" \
            "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz" \
            "$FFMPEG_SHA256"
        fetch_tarball "dav1d-$DAV1D_VERSION" \
            "https://downloads.videolan.org/pub/videolan/dav1d/${DAV1D_VERSION}/dav1d-${DAV1D_VERSION}.tar.xz" \
            "$DAV1D_SHA256"
    fi

    fetch_tarball "freetype-$FREETYPE_VERSION" \
        "https://download.savannah.gnu.org/releases/freetype/freetype-${FREETYPE_VERSION}.tar.xz" \
        "$FREETYPE_SHA256"
    fetch_tarball "fribidi-$FRIBIDI_VERSION" \
        "https://github.com/fribidi/fribidi/releases/download/v${FRIBIDI_VERSION}/fribidi-${FRIBIDI_VERSION}.tar.xz" \
        "$FRIBIDI_SHA256"
    fetch_tarball "harfbuzz-$HARFBUZZ_VERSION" \
        "https://github.com/harfbuzz/harfbuzz/releases/download/${HARFBUZZ_VERSION}/harfbuzz-${HARFBUZZ_VERSION}.tar.xz" \
        "$HARFBUZZ_SHA256"
    local unibreak_tag="libunibreak_${LIBUNIBREAK_VERSION//./_}"
    fetch_tarball "libunibreak-$LIBUNIBREAK_VERSION" \
        "https://github.com/adah1972/libunibreak/releases/download/${unibreak_tag}/libunibreak-${LIBUNIBREAK_VERSION}.tar.gz" \
        "$LIBUNIBREAK_SHA256"
    fetch_tarball "libass-$LIBASS_VERSION" \
        "https://github.com/libass/libass/releases/download/${LIBASS_VERSION}/libass-${LIBASS_VERSION}.tar.xz" \
        "$LIBASS_SHA256"
}

build_ffmpeg_stack_for_target() {
    local platform=$1
    local arch=$2
    local key="${platform}-${arch}"
    local install_dir="$BUILD_DIR/install-$key"
    local cflags host_arg
    cflags="$(target_cflags "$platform" "$arch")"
    host_arg="$(target_host_arg "$arch")"

    if [ "$BUILD_FFMPEG" -eq 1 ]; then
        echo ""
        echo "Building dav1d for $key..."
        local bd="$BUILD_DIR/dav1d-build-$key"
        rm -rf "$bd" && mkdir -p "$bd"
        write_meson_cross_file "$platform" "$arch" "$bd/cross.txt"
        meson setup "$bd" "$BUILD_DIR/dav1d-$DAV1D_VERSION" \
            --prefix="$install_dir" --cross-file="$bd/cross.txt" \
            --default-library=static --buildtype=release \
            -Denable_tools=false -Denable_tests=false
        ninja -C "$bd" -j"$JOBS" install
    fi

    echo ""
    echo "Building freetype for $key..."
    local bd="$BUILD_DIR/freetype-build-$key"
    rm -rf "$bd" && mkdir -p "$bd"
    (cd "$bd"
        "$BUILD_DIR/freetype-$FREETYPE_VERSION/configure" \
            --prefix="$install_dir" "$host_arg" \
            --enable-static --disable-shared \
            --with-png=no --with-harfbuzz=no --with-brotli=no --with-zlib=no --with-bzip2=no \
            CC=clang CFLAGS="$cflags -O2" LDFLAGS="$cflags"
        make -j"$JOBS" install)

    echo ""
    echo "Building fribidi for $key..."
    bd="$BUILD_DIR/fribidi-build-$key"
    rm -rf "$bd" && cp -R "$BUILD_DIR/fribidi-$FRIBIDI_VERSION" "$bd"
    (cd "$bd"
        ./configure --prefix="$install_dir" "$host_arg" \
            --enable-static --disable-shared \
            CC=clang CFLAGS="$cflags -O2" LDFLAGS="$cflags"
        make -j"$JOBS" install)

    echo ""
    echo "Building harfbuzz for $key..."
    bd="$BUILD_DIR/harfbuzz-build-$key"
    rm -rf "$bd" && mkdir -p "$bd"
    write_meson_cross_file "$platform" "$arch" "$bd/cross.txt"
    PKG_CONFIG_LIBDIR="$install_dir/lib/pkgconfig" \
    meson setup "$bd" "$BUILD_DIR/harfbuzz-$HARFBUZZ_VERSION" \
        --prefix="$install_dir" --cross-file="$bd/cross.txt" \
        --default-library=static --buildtype=release \
        -Dtests=disabled -Ddocs=disabled -Dglib=disabled -Dgobject=disabled \
        -Dcairo=disabled -Dicu=disabled -Dfreetype=enabled -Dutilities=disabled
    ninja -C "$bd" -j"$JOBS" install

    echo ""
    echo "Building libunibreak for $key..."
    bd="$BUILD_DIR/libunibreak-build-$key"
    rm -rf "$bd" && cp -R "$BUILD_DIR/libunibreak-$LIBUNIBREAK_VERSION" "$bd"
    (cd "$bd"
        ./configure --prefix="$install_dir" "$host_arg" \
            --enable-static --disable-shared \
            CC=clang CFLAGS="$cflags -O2" LDFLAGS="$cflags"
        make -j"$JOBS" install)

    echo ""
    echo "Building libass for $key..."
    bd="$BUILD_DIR/libass-build-$key"
    rm -rf "$bd" && cp -R "$BUILD_DIR/libass-$LIBASS_VERSION" "$bd"
    (cd "$bd"
        PKG_CONFIG_LIBDIR="$install_dir/lib/pkgconfig" \
        ./configure --prefix="$install_dir" "$host_arg" \
            --enable-static --disable-shared \
            --disable-fontconfig --enable-libunibreak --disable-require-system-font-provider \
            CC=clang CFLAGS="$cflags -O2" LDFLAGS="$cflags"
        make -j"$JOBS" install)

    if [ "$BUILD_FFMPEG" -eq 1 ]; then
        echo ""
        echo "Building FFmpeg for $key..."
        bd="$BUILD_DIR/ffmpeg-build-$key"
        rm -rf "$bd" && mkdir -p "$bd"
        local extra_args=(--enable-network)
        if is_ios_platform "$platform"; then
            local sdk
            sdk="$(ios_sdk_path "$platform")"
            extra_args+=(--sysroot="$sdk" --disable-autodetect --enable-zlib)
        fi
        # The Apple SDK ships libxml2 headers and stubs without pkg-config metadata.
        local xml_root="${sdk:-$(xcrun --sdk macosx --show-sdk-path)}/usr/include/libxml2"
        cat > "$install_dir/lib/pkgconfig/libxml-2.0.pc" <<EOF
Name: libxml2
Description: Apple SDK XML parser
Version: 2.9
Libs: -lxml2
Cflags: -I$xml_root
EOF
        (cd "$bd"
            PKG_CONFIG_LIBDIR="$install_dir/lib/pkgconfig" \
            "$BUILD_DIR/ffmpeg-$FFMPEG_VERSION/configure" \
                --prefix="$install_dir" \
                --arch="$arch" \
                --enable-cross-compile \
                --target-os=darwin \
                --cc=clang --cxx=clang++ \
                --pkg-config=pkg-config --pkg-config-flags="--static" \
                --extra-cflags="$cflags" --extra-ldflags="$cflags" \
                "${extra_args[@]}" \
                --enable-static --disable-shared --enable-pic \
                --disable-programs --disable-doc --disable-htmlpages --disable-manpages --disable-podpages --disable-txtpages \
                --enable-videotoolbox --enable-audiotoolbox --enable-libdav1d --enable-libass \
                --enable-securetransport --enable-libxml2 --disable-debug \
                --disable-avfilter --disable-avdevice --disable-encoders --disable-muxers \
                --enable-muxer=spdif --enable-muxer=mov --enable-muxer=mp4 --enable-muxer=matroska \
                --disable-devices --disable-outdevs --disable-indevs \
                --enable-protocol=file --enable-protocol=pipe
            make -j"$JOBS"
            local lib
            for lib in "${FFMPEG_LIBS[@]}"; do
                rm -rf "$install_dir/include/$lib"
            done
            make install)
    fi
}

install_ffmpeg_stack() {
    local platform=$1
    local out="$FFMPEG_OUTPUT/$platform"
    local libs=("${SUBTITLE_LIBS[@]}")
    local header_options=()
    local lib
    if [ "$BUILD_FFMPEG" -eq 1 ]; then
        libs+=("${FFMPEG_LIBS[@]}" libdav1d)
        header_options+=(--delete --exclude=/libbluray/ --exclude=/udfread/)
    else
        for lib in "${FFMPEG_LIBS[@]}" dav1d libbluray udfread; do
            header_options+=(--exclude="/$lib/")
        done
    fi

    mkdir -p "$out/lib" "$out/include"
    if [ "$platform" = "macos" ]; then
        local stage="$BUILD_DIR/universal-macos"
        local arm64_install="$BUILD_DIR/install-macos-arm64"
        local x86_64_install="$BUILD_DIR/install-macos-x86_64"
        mkdir -p "$stage"
        for lib in "${libs[@]}"; do
            lipo_universal "$arm64_install/lib/$lib.a" "$x86_64_install/lib/$lib.a" "$stage/$lib.a"
        done
        rsync -a "${header_options[@]}" "$arm64_install/include/" "$out/include/"
        for lib in "${libs[@]}"; do
            mv "$stage/$lib.a" "$out/lib/$lib.a"
        done
    else
        local ios_install="$BUILD_DIR/install-$platform-arm64"
        rsync -a "${header_options[@]}" "$ios_install/include/" "$out/include/"
        for lib in "${libs[@]}"; do
            cp "$ios_install/lib/$lib.a" "$out/lib/$lib.a"
        done
    fi
}

enabled_ios_platforms() {
    [ "$BUILD_IOS" -eq 1 ] && echo ios
    [ "$BUILD_IOS_SIM" -eq 1 ] && echo ios-simulator
    return 0
}

# --- libudfread + libbluray ---

build_bluray_component() {
    mkdir -p "$BUILD_DIR" "$FFMPEG_OUTPUT/licenses"
    cd "$BUILD_DIR"

    fetch_tarball "libbluray-$BLURAY_VERSION" \
        "https://download.videolan.org/pub/videolan/libbluray/$BLURAY_VERSION/libbluray-$BLURAY_VERSION.tar.xz" \
        "$BLURAY_SHA256"
    fetch_tarball "libudfread-$UDFREAD_VERSION" \
        "https://download.videolan.org/pub/videolan/libudfread/libudfread-$UDFREAD_VERSION.tar.xz" \
        "$UDFREAD_SHA256"

    cp "libbluray-$BLURAY_VERSION/COPYING" "$FFMPEG_OUTPUT/licenses/libbluray.txt"
    cp "libudfread-$UDFREAD_VERSION/COPYING" "$FFMPEG_OUTPUT/licenses/libudfread.txt"

    if [ "$BUILD_MACOS" -eq 1 ]; then
        local arch
        for arch in "${MACOS_ARCHS[@]}"; do
            local key="macos-$arch"
            local prefix="$BUILD_DIR/install-bluray-$key"
            local cross="$BUILD_DIR/bluray-$key.ini"
            write_meson_cross_file macos "$arch" "$cross"
            local common=(--cross-file "$cross" --prefix "$prefix" --libdir lib --default-library static --buildtype release)
            rm -rf "$BUILD_DIR/udf-$key" "$BUILD_DIR/bluray-$key"
            meson setup "$BUILD_DIR/udf-$key" "$BUILD_DIR/libudfread-$UDFREAD_VERSION" "${common[@]}" -Denable_examples=false
            ninja -C "$BUILD_DIR/udf-$key" -j"$JOBS" install
            PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" \
            meson setup "$BUILD_DIR/bluray-$key" "$BUILD_DIR/libbluray-$BLURAY_VERSION" "${common[@]}" \
                -Dbdj_jar=disabled -Denable_tools=false -Dfreetype=disabled -Dfontconfig=disabled -Dlibxml2=disabled
            ninja -C "$BUILD_DIR/bluray-$key" -j"$JOBS" install
        done

        mkdir -p "$FFMPEG_OUTPUT/macos/lib" "$FFMPEG_OUTPUT/macos/include"
        local library
        for library in bluray udfread; do
            lipo_universal \
                "$BUILD_DIR/install-bluray-macos-arm64/lib/lib$library.a" \
                "$BUILD_DIR/install-bluray-macos-x86_64/lib/lib$library.a" \
                "$FFMPEG_OUTPUT/macos/lib/lib$library.a"
        done
        rm -rf "$FFMPEG_OUTPUT/macos/include/libbluray" "$FFMPEG_OUTPUT/macos/include/udfread"
        cp -R "$BUILD_DIR/install-bluray-macos-arm64/include/libbluray" "$FFMPEG_OUTPUT/macos/include/"
        cp -R "$BUILD_DIR/install-bluray-macos-arm64/include/udfread" "$FFMPEG_OUTPUT/macos/include/"
    fi

    local ios_platform
    for ios_platform in $(enabled_ios_platforms); do
        local key="$ios_platform-arm64"
        local prefix="$BUILD_DIR/install-bluray-$key"
        local cross="$BUILD_DIR/bluray-$key.ini"
        write_meson_cross_file "$ios_platform" arm64 "$cross"

        # iOS has no DiskArbitration. Use the upstream file-only mount fallback on a copy.
        rm -rf "$BUILD_DIR/libbluray-ios" "$BUILD_DIR/udf-$key" "$BUILD_DIR/bluray-$key"
        cp -R "$BUILD_DIR/libbluray-$BLURAY_VERSION" "$BUILD_DIR/libbluray-ios"
        sed -i '' "s/, 'DiskArbitration'//" "$BUILD_DIR/libbluray-ios/meson.build"
        sed -i '' "s/mount_darwin.c/mount.c/" "$BUILD_DIR/libbluray-ios/src/meson.build"

        local common=(--cross-file "$cross" --prefix "$prefix" --libdir lib --default-library static --buildtype release)
        meson setup "$BUILD_DIR/udf-$key" "$BUILD_DIR/libudfread-$UDFREAD_VERSION" "${common[@]}" -Denable_examples=false
        ninja -C "$BUILD_DIR/udf-$key" -j"$JOBS" install
        PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" \
        meson setup "$BUILD_DIR/bluray-$key" "$BUILD_DIR/libbluray-ios" "${common[@]}" \
            -Dbdj_jar=disabled -Denable_tools=false -Dfreetype=disabled -Dfontconfig=disabled -Dlibxml2=disabled
        ninja -C "$BUILD_DIR/bluray-$key" -j"$JOBS" install

        local out="$FFMPEG_OUTPUT/$ios_platform"
        mkdir -p "$out/lib" "$out/include"
        cp "$prefix/lib/libbluray.a" "$out/lib/libbluray.a"
        cp "$prefix/lib/libudfread.a" "$out/lib/libudfread.a"
        rm -rf "$out/include/libbluray" "$out/include/udfread"
        cp -R "$prefix/include/libbluray" "$out/include/"
        cp -R "$prefix/include/udfread" "$out/include/"
    done
}

# --- Rust TrueHD / DTS:X decoder ---

build_truehd_component() {
    echo ""
    echo "Building TrueHD / DTS:X decoder..."
    (
        cd "$TRUEHD_DIR"
        export CARGO_TARGET_DIR="$PWD/target"

        if [ "$BUILD_MACOS" -eq 1 ]; then
            export MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN_VERSION"
            local target
            for target in aarch64-apple-darwin x86_64-apple-darwin; do
                cargo build --locked --release --target "$target"
            done
            mkdir -p lib/macos
            lipo_universal \
                target/aarch64-apple-darwin/release/libvidcore_truehd.a \
                target/x86_64-apple-darwin/release/libvidcore_truehd.a \
                lib/macos/libvidcore_truehd.a
            cargo test --locked --release
        fi

        if [ "$BUILD_IOS" -eq 1 ]; then
            export IPHONEOS_DEPLOYMENT_TARGET="$IOS_MIN_VERSION"
            if [ -d "$(rustc --print sysroot)/lib/rustlib/aarch64-apple-ios/lib" ]; then
                cargo build --locked --release --target aarch64-apple-ios
            else
                RUSTC_BOOTSTRAP=1 cargo build -Zbuild-std=std,panic_abort --locked --release --target aarch64-apple-ios
            fi
            mkdir -p lib/ios
            cp target/aarch64-apple-ios/release/libvidcore_truehd.a lib/ios/libvidcore_truehd.a
        fi

        if [ "$BUILD_IOS_SIM" -eq 1 ]; then
            export IPHONEOS_DEPLOYMENT_TARGET="$IOS_MIN_VERSION"
            if [ -d "$(rustc --print sysroot)/lib/rustlib/aarch64-apple-ios-sim/lib" ]; then
                cargo build --locked --release --target aarch64-apple-ios-sim
            else
                RUSTC_BOOTSTRAP=1 cargo build -Zbuild-std=std,panic_abort --locked --release --target aarch64-apple-ios-sim
            fi
            mkdir -p lib/ios-simulator
            cp target/aarch64-apple-ios-sim/release/libvidcore_truehd.a lib/ios-simulator/libvidcore_truehd.a
        fi

        rm -rf "$CARGO_TARGET_DIR"
    )
}

cleanup() {
    [ -d "$BUILD_DIR" ] || return 0
    echo ""
    if [ "$AUTO_CLEAN" -eq 1 ]; then
        rm -rf "$BUILD_DIR"
        echo "Build directory cleaned up."
        return
    fi
    read -p "Clean up build directory ($BUILD_DIR)? [y/N] " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        rm -rf "$BUILD_DIR"
        echo "Build directory cleaned up."
    else
        echo "Build directory preserved at: $BUILD_DIR"
    fi
}

main() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --macos) BUILD_MACOS=1 ;;
            --ios) BUILD_IOS=1 ;;
            --ios-simulator) BUILD_IOS_SIM=1 ;;
            --ffmpeg) BUILD_FFMPEG=1 ;;
            --libass-only) BUILD_LIBASS_ONLY=1 ;;
            --bluray) BUILD_BLURAY=1 ;;
            --truehd) BUILD_TRUEHD=1 ;;
            --yes) AUTO_CLEAN=1 ;;
            -h|--help)
                sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
                exit 0
                ;;
            *) echo "Unknown option: $arg" >&2; exit 1 ;;
        esac
    done

    if [ "$BUILD_MACOS" -eq 0 ] && [ "$BUILD_IOS" -eq 0 ] && [ "$BUILD_IOS_SIM" -eq 0 ]; then
        BUILD_MACOS=1
        BUILD_IOS=1
    fi

    if [ "$BUILD_FFMPEG" -eq 0 ] && [ "$BUILD_LIBASS_ONLY" -eq 0 ] && [ "$BUILD_BLURAY" -eq 0 ] && [ "$BUILD_TRUEHD" -eq 0 ]; then
        BUILD_FFMPEG=1
        BUILD_BLURAY=1
        BUILD_TRUEHD=1
    fi

    check_dependencies

    if [ "$BUILD_FFMPEG" -eq 1 ] || [ "$BUILD_LIBASS_ONLY" -eq 1 ]; then
        download_ffmpeg_sources
        if [ "$BUILD_MACOS" -eq 1 ]; then
            local arch
            for arch in "${MACOS_ARCHS[@]}"; do
                build_ffmpeg_stack_for_target macos "$arch"
            done
            install_ffmpeg_stack macos
        fi
        local ios_platform
        for ios_platform in $(enabled_ios_platforms); do
            build_ffmpeg_stack_for_target "$ios_platform" arm64
            install_ffmpeg_stack "$ios_platform"
        done
    fi

    if [ "$BUILD_BLURAY" -eq 1 ]; then
        build_bluray_component
    fi

    if [ "$BUILD_TRUEHD" -eq 1 ]; then
        build_truehd_component
    fi

    cleanup
    echo ""
    echo "Done."
}

main "$@"
