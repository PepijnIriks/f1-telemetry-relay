#!/usr/bin/env bash
# Builds F1-Collector-Setup.exe: packs this repository (as committed) into payload.zip and cross-compiles
# the setup program for 64-bit Windows. Needs Go 1.21+ and git. Output: installer/F1-Collector-Setup.exe
set -euo pipefail
cd "$(dirname "$0")"
git -C .. archive --format=zip -o installer/payload.zip HEAD -- . ':(exclude)installer' ':(exclude).github'
echo "$(git -C .. describe --tags --always --dirty) ($(date +%Y-%m-%d))" > version.txt
[ -f go.mod ] || go mod init f1setup >/dev/null 2>&1
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o F1-Collector-Setup.exe .
rm payload.zip
echo "Built installer/F1-Collector-Setup.exe ($(cat version.txt))"
