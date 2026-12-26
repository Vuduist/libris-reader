#!/bin/bash
# Собирает помощника и ставит виджет. Нужен Dart из Flutter SDK для linux-arm64.
set -e
cd "$(dirname "$0")/.."
dart pub get
mkdir -p ~/.local/bin
dart compile exe omalauncher/libris.dart -o ~/.local/bin/libris
cp omalauncher/libris.owl ~/.config/omalauncher/widgets/30-libris.owl
