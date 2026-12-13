#!/usr/bin/env sh
# Baut die Bridge fuer alle Zielplattformen nach ../dist/
set -eu
cd "$(dirname "$0")"
VERSION="${VERSION:-0.1.0}"
OUT="../dist"
mkdir -p "$OUT"
go vet ./...
for target in windows/amd64 darwin/arm64 darwin/amd64 linux/amd64; do
  GOOS="${target%/*}"; GOARCH="${target#*/}"
  EXT=""; [ "$GOOS" = "windows" ] && EXT=".exe"
  NAME="ma3-mcp-bridge-$GOOS-$GOARCH$EXT"
  echo "-> $NAME"
  CGO_ENABLED=0 GOOS="$GOOS" GOARCH="$GOARCH" \
    go build -trimpath -ldflags "-s -w -X main.version=$VERSION" -o "$OUT/$NAME" .
done
