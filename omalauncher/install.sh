#!/bin/bash
# Ставит виджет и его помощника из последнего релиза. Запускать в Linux лаунчера.
set -e
from=https://github.com/Vuduist/libris-reader/releases/latest/download
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
curl -fL --retry 3 -o "$temp/libris" "$from/libris-linux-arm64"
curl -fL --retry 3 -o "$temp/libris.owl" "$from/libris.owl"
mkdir -p ~/.local/bin
install -m 755 "$temp/libris" ~/.local/bin/libris.new
mv ~/.local/bin/libris.new ~/.local/bin/libris
cp "$temp/libris.owl" ~/.config/omalauncher/widgets/30-libris.owl
