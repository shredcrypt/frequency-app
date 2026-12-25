#!/bin/zsh
# Proves the Swift app can read a database written by the Go core with the same key.
# (Both sides must use SQLCipher `hexkey`; a mismatch makes the app show an empty inbox.)
set -euo pipefail
ROOT=${0:A:h:h}
CORE=${1:-$ROOT/build/DerivedData/Build/Products/Debug/Frequency.app/Contents/Helpers/frequency-core}
T=$(mktemp -d)
trap 'rm -rf $T' EXIT
KEY=$(openssl rand -hex 32)
(echo $KEY; sleep 2) | $CORE --data-dir $T/data --imessage-agent /nonexistent >/dev/null 2>&1
cat > $T/main.swift <<SWIFT
import Foundation
extension Data { var hex: String { map { String(format: "%02x", \$0) }.joined() } }
let h = "$KEY"; var b = [UInt8](); var i = h.startIndex
while i < h.endIndex { let j = h.index(i, offsetBy: 2); b.append(UInt8(h[i..<j], radix: 16)!); i = j }
do {
  let db = try Database(url: URL(fileURLWithPath: "$T/data/frequency.db"), key: Data(b))
  guard db.accounts().contains(where: { \$0.network == "imessage" }) else { print("FAIL: no rows"); exit(1) }
  print("PASS: app reads the core's encrypted database")
} catch { print("FAIL:", error); exit(1) }
SWIFT
swiftc -O -I $ROOT/App/Support/CSQLCipher -L $ROOT/third_party/sqlcipher/lib -framework Security -o $T/t \
  $ROOT/App/Store/Database.swift $ROOT/App/Store/Queries.swift $T/main.swift
$T/t
