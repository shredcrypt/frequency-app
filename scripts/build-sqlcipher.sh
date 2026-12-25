#!/bin/zsh
# Builds SQLCipher (CommonCrypto backend, FTS5) as a static lib shared by the Go core and the Swift app.
# Output: third_party/sqlcipher/{include/sqlite3.h, lib/libsqlite3.a}
# The archive is named libsqlite3.a on purpose: mattn/go-sqlite3 (tag libsqlite3) links -lsqlite3,
# and with our dir first in -L the linker picks this archive instead of the system dylib.
set -euo pipefail
ROOT=${0:A:h:h}
TP=$ROOT/third_party
AMAL=$TP/sqlcipher-build
OUT=$TP/sqlcipher
if [[ ! -f $AMAL/sqlite3.c ]]; then
  [[ -d $TP/sqlcipher-src ]] || git clone --depth 1 --branch v4.20.0 https://github.com/sqlcipher/sqlcipher.git $TP/sqlcipher-src
  rm -rf $AMAL && mkdir -p $AMAL && cd $AMAL
  $TP/sqlcipher-src/configure --with-tempstore=yes --enable-fts5 \
    CFLAGS="-DSQLITE_HAS_CODEC -DSQLCIPHER_CRYPTO_CC" >/dev/null
  make sqlite3.c >/dev/null
fi
mkdir -p $OUT/include $OUT/lib
cp $AMAL/sqlite3.h $OUT/include/
FLAGS=(-O2 -arch arm64 -mmacosx-version-min=14.0 -fno-common
  -DSQLITE_HAS_CODEC -DSQLCIPHER_CRYPTO_CC -DSQLITE_TEMP_STORE=2 -DSQLITE_THREADSAFE=1
  -DSQLITE_EXTRA_INIT=sqlcipher_extra_init -DSQLITE_EXTRA_SHUTDOWN=sqlcipher_extra_shutdown
  -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_COLUMN_METADATA -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1
  -DSQLITE_DEFAULT_MEMSTATUS=0 -DSQLITE_DQS=0 -DSQLITE_DEFAULT_CACHE_SIZE=-2000
  -DSQLITE_ENABLE_UNLOCK_NOTIFY)
clang $FLAGS -c $AMAL/sqlite3.c -o $AMAL/sqlite3.o
rm -f $OUT/lib/libsqlite3.a
ar rcs $OUT/lib/libsqlite3.a $AMAL/sqlite3.o
echo "built $OUT/lib/libsqlite3.a"
