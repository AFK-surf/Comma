#!/bin/sh
# Usage: install.sh <npm package root> <tar 8 tarball>
# Replaces npm's bundled tar with the adapter in this directory. The tar 8
# package goes to the adapter's own node_modules, so only npm's
# `require('tar')` reaches it, through the adapter.
set -eu
adapter_dir=$(cd "$(dirname "$0")" && pwd)
target="$1/node_modules/tar"
tarball="$2"
staging=$(mktemp -d)
mkdir -p "$staging/node_modules/tar"
tar -xzf "$tarball" -C "$staging/node_modules/tar" --strip-components=1
cp "$adapter_dir/index.js" "$adapter_dir/package.json" "$staging/"
rm -rf "$target"
mv "$staging" "$target"
chmod -R a+rX "$target"
