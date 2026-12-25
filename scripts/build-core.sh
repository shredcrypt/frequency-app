#!/bin/zsh
# Builds frequency-core (Go) against our static SQLCipher and signs it with hardened runtime.
# Usage: scripts/build-core.sh [output-path] [codesign-identity]
# Called by the Xcode "Build core" phase, which passes the app's Helpers dir and signing identity.
set -euo pipefail
ROOT=${0:A:h:h}
OUT=${1:-$ROOT/build/frequency-core}
IDENTITY=${2:-}
export PATH="/opt/homebrew/bin:$PATH"
[[ -f $ROOT/third_party/sqlcipher/lib/libsqlite3.a ]] || $ROOT/scripts/build-sqlcipher.sh
export CGO_ENABLED=1 GOOS=darwin GOARCH=arm64
[[ -f /opt/homebrew/opt/opus/lib/libopus.a ]] || brew install opus
export CGO_CFLAGS="-I$ROOT/third_party/sqlcipher/include -I/opt/homebrew/opt/opus/include -DSQLITE_HAS_CODEC -mmacosx-version-min=14.0"
LIBSIGNAL=$ROOT/third_party/libsignal/target/release
if [[ ! -f $LIBSIGNAL/libsignal_ffi.a ]]; then
  if [[ ! -f $ROOT/third_party/libsignal/Cargo.toml ]]; then
    echo "downloading Signal's library…"
    rm -rf $ROOT/third_party/libsignal && git init -q $ROOT/third_party/libsignal
    git -C $ROOT/third_party/libsignal fetch -q --depth 1 https://github.com/signalapp/libsignal.git 4beb029d8a941f81e7d9c6d8af1ed25a677569a8
    git -C $ROOT/third_party/libsignal checkout -q FETCH_HEAD
  fi
  echo "building Signal's Rust library (one time, ~5 min)…"
  (cd $ROOT/third_party/libsignal && RUSTFLAGS="-Ctarget-feature=-crt-static" RUSTC_WRAPPER="" cargo build -p libsignal-ffi --profile=release)
fi
export CGO_LDFLAGS="-L$ROOT/third_party/sqlcipher/lib -L$LIBSIGNAL /opt/homebrew/opt/opus/lib/libopus.a -framework Security -framework CoreFoundation -mmacosx-version-min=14.0"
mkdir -p ${OUT:h}
cd $ROOT/core
go build -tags "libsqlite3 sqlite_fts5" -trimpath -ldflags "-s -w" -o $OUT ./cmd/frequency-core
if [[ -n $IDENTITY && $IDENTITY != "-" ]]; then
  codesign --force --options runtime --timestamp=none -s "$IDENTITY" $OUT
else
  codesign --force --options runtime -s - $OUT
fi
echo "built $OUT"
