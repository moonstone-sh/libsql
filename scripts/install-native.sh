#!/bin/sh
# Build the Rust module and place it where the env's package.cpath finds it.
set -eu
profile=${1:-release}
if [ "$profile" = release ]; then cargo build --release; else cargo build; fi
case "$(uname -s)" in
Darwin) ext=dylib ;;
*) ext=so ;;
esac
dest=.moonstone/env/lib/lua/5.1
mkdir -p "$dest"
cp "target/$profile/liblibsql_native.$ext" "$dest/libsql_native.so"
