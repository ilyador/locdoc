#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cargo build --manifest-path Replica/Cargo.toml --target-dir Replica/target --locked
xcrun swiftc -parse-as-library -I Replica/include -L Replica/target/debug \
    -llocdoc_replica -lsqlite3 App/{API,EditorCache,FileQueue,MediaCache,Models,Replica,SyncSession,SyncStore,SyncWire}.swift \
    Integration/Live.swift -o "$out/live"
"$out/live" "$@"
