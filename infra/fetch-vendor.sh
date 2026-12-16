#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Download build-time vendor artifacts into broker/vendor/ (github.com may be unreachable;
# falls back to the GitHub API asset endpoint). Does not need config.env.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "FAIL: $*"; exit 1; }
if [ -z "${CRICTL_VERSION:-}" ]; then
  for f in "$ROOT/config.env" "$ROOT/config.env.example"; do
    [ -f "$f" ] && CRICTL_VERSION="$(sed -n 's/^CRICTL_VERSION=\([^ #]*\).*/\1/p' "$f" | tail -1)" && [ -n "$CRICTL_VERSION" ] && break
  done
fi
[ -n "${CRICTL_VERSION:-}" ] || die "CRICTL_VERSION not set"
VENDOR="$ROOT/broker/vendor"; mkdir -p "$VENDOR"
REPO=kubernetes-sigs/cri-tools
FILE="crictl-${CRICTL_VERSION}-linux-amd64.tar.gz"
RELEASE_JSON=""

# fetch NAME DEST: direct release URL first, then GitHub API asset URL
fetch() {
  local name="$1" dest="$2" url
  if curl -fsSL --connect-timeout 15 -o "$dest.part" \
       "https://github.com/$REPO/releases/download/$CRICTL_VERSION/$name"; then
    mv "$dest.part" "$dest"; return 0
  fi
  log "direct download of $name failed; falling back to GitHub API"
  if [ -z "$RELEASE_JSON" ]; then
    RELEASE_JSON="$(curl -fsSL --connect-timeout 15 \
      "https://api.github.com/repos/$REPO/releases/tags/$CRICTL_VERSION")" || die "GitHub API release lookup failed"
  fi
  url="$(printf '%s' "$RELEASE_JSON" | python3 -c '
import json, sys
name = sys.argv[1]
for a in json.load(sys.stdin).get("assets", []):
    if a.get("name") == name:
        print(a["url"]); break
' "$name")"
  [ -n "$url" ] || die "asset $name not found in release $CRICTL_VERSION"
  curl -fsSL --connect-timeout 15 -H 'Accept: application/octet-stream' -o "$dest.part" "$url" \
    || die "download of $name via API failed"
  mv "$dest.part" "$dest"
}

if [ -f "$VENDOR/$FILE" ]; then
  log "$FILE already present, skipping download"
else
  log "downloading $FILE"
  fetch "$FILE" "$VENDOR/$FILE"
fi
fetch "$FILE.sha256" "$VENDOR/$FILE.sha256"
want="$(awk '{print $1}' "$VENDOR/$FILE.sha256")"
got="$( (sha256sum "$VENDOR/$FILE" 2>/dev/null || shasum -a 256 "$VENDOR/$FILE") | awk '{print $1}')"
if [ "$want" != "$got" ]; then
  rm -f "$VENDOR/$FILE"
  die "sha256 mismatch for $FILE: want $want got $got (file removed)"
fi
log "verified $FILE sha256=$got"
echo "$got  $FILE"
