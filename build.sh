#!/bin/zsh
set -euo pipefail
swiftc -O show-desktop.swift -o show-desktop
./show-desktop --selftest
