#!/usr/bin/env bash
# Build static, unsigned dependencies outside the checkout. No team credentials required.
set -euo pipefail
if [[ $# -ne 1 || "$1" != /* || "$1" == '/' || "$1" == *[[:space:]]* ]]; then
  echo 'Usage: ios/TransportDependencies/prepare.sh /absolute/scratch/path-without-spaces' >&2
  exit 2
fi
root=$1
mkdir -p "$root"
root=$(cd "$root" && pwd -P)
source_dir=$(cd "$(dirname "$0")/../.." && pwd -P)
if [[ "$root" == "$source_dir" || "$root" == "$source_dir/"* ]]; then
  echo 'Select a build directory outside the checkout.' >&2
  exit 2
fi

openssl=openssl-3.5.10
ssh=libssh2-1.11.1
download() {
  local archive="$root/$1.tar.gz" url=$2 sha256=$3
  if [[ ! -f "$archive" ]]; then
    curl --proto '=https' --proto-redir '=https' --fail --silent --show-error --location \
      --retry 2 "$url" -o "$archive.part"
    printf '%s  %s\n' "$sha256" "$archive.part" | shasum -a 256 -c -
    mv "$archive.part" "$archive"
  fi
  printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 -c -
}

download "$openssl" "https://github.com/openssl/openssl/releases/download/$openssl/$openssl.tar.gz" \
  809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
download "$ssh" "https://libssh2.org/download/$ssh.tar.gz" \
  d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7

build() (
  local platform=$1 configuration=$2 target=$3
  local prefix="$root/$platform" work
  local cross=() jobs=3
  work=$(mktemp -d "$root/build-$platform.XXXXXXXX")
  mkdir -p "$prefix/include" "$prefix/lib"
  cd "$work"
  tar xzf "$root/$openssl.tar.gz"
  tar xzf "$root/$ssh.tar.gz"
  if [[ $platform != linux ]]; then
    export SDKROOT
    SDKROOT=$(xcrun --sdk "$platform" --show-sdk-path)
    export CC CXX CPP CXXCPP
    CC=$(xcrun --sdk "$platform" --find clang)
    CXX=$(xcrun --sdk "$platform" --find clang++)
    CPP="$CC -E -target $target -isysroot $SDKROOT"
    CXXCPP="$CXX -E -target $target -isysroot $SDKROOT"
    export CFLAGS="-O2 -target $target -isysroot $SDKROOT"
    export CXXFLAGS="$CFLAGS"
    export LDFLAGS="-target $target -isysroot $SDKROOT"
    cross=("--build=$("$work/$ssh/config.guess")" --host=aarch64-apple-ios)
    jobs=$(sysctl -n hw.ncpu)
  fi

  (
    cd "$openssl"
    ./Configure "$configuration" no-shared no-tests no-module no-dso no-autoload-config \
      no-engine no-legacy no-apps --prefix="$prefix" --libdir=lib
    make -j "$jobs" build_libs
    cp libcrypto.a libssl.a "$prefix/lib/"
  )
  (
    cd "$ssh"
    export CPPFLAGS="-I$work/$openssl/include"
    export LDFLAGS="-L$prefix/lib ${LDFLAGS:-}"
    ./configure "${cross[@]}" --prefix="$prefix" --with-crypto=openssl \
      --with-pic --without-libz --disable-shared --enable-static --disable-examples-build
    make -C src -j "$jobs"
    cp src/.libs/libssh2.a "$prefix/lib/"
    cp include/libssh2.h include/libssh2_publickey.h include/libssh2_sftp.h "$prefix/include/"
  )
  cat > "$prefix/include/module.modulemap" <<'EOF'
module CLibSSH2 [system] {
    header "libssh2.h"
    header "libssh2_sftp.h"
    link "ssh2"
    link "crypto"
    export *
}
EOF
  if [[ $platform != linux ]]; then
    xcrun lipo "$prefix/lib/libssh2.a" -verify_arch arm64
    xcrun lipo "$prefix/lib/libcrypto.a" -verify_arch arm64
  fi
  echo "Prepared $platform transport libraries in $prefix"
)

case "$(uname -s)" in
  Darwin)
    build iphonesimulator iossimulator-arm64-xcrun arm64-apple-ios17.0-simulator
    build iphoneos ios64-xcrun arm64-apple-ios17.0
    ;;
  Linux) build linux linux-x86_64 native ;;
  *) echo "Unsupported host" >&2; exit 2 ;;
esac
