#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # variables used by sourced files, remote scripts or kept for readability; unused loop counters
# tests/lp-retry-selftest.sh - offline self-test (no AWS) of the AccessDenied handling added with the v0.9 read-only
# tightening: wait_ssm_online (infra/lib.sh; IAM propagation right after the admin attached the ops policies) and qt
# (lp/10-deploy.sh; a KMS tag read that is AccessDenied means "not tagged Project=<P>"). A stub `aws` on PATH plays the API.
#   bash tests/lp-retry-selftest.sh      -> "cases: <n>, failures: <m>", exit 1 on any failure
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin"; STATE="$W"
cat > "$W/bin/aws" <<'STUB'
#!/bin/bash
c=$(cat "$UT_DIR/count" 2>/dev/null || echo 0); c=$((c+1)); echo $c > "$UT_DIR/count"
case "$UT_MODE" in
  denied2) [ $c -le 2 ] && { echo "An error occurred (AccessDeniedException) when calling the DescribeInstanceInformation operation: not authorized" >&2; exit 254; }; echo Online ;;
  other) echo "An error occurred (ThrottlingException): Rate exceeded" >&2; exit 254 ;;
  denied) echo "An error occurred (AccessDeniedException) when calling the ListResourceTags operation" >&2; exit 254 ;;
  notfound) echo "An error occurred (NotFoundException) when calling the ListResourceTags operation" >&2; exit 254 ;;
  ok) echo nitrotpmpoc ;;
esac
STUB
chmod +x "$W/bin/aws"; export PATH="$W/bin:$PATH" UT_DIR="$W"
# the functions under test, taken from the shipped scripts (lib.sh itself loads config.env when sourced)
eval "$(sed -n '/^log() /p;/^die() /p;/^wait_ssm_online() {/,/^}/p' "$ROOT/infra/lib.sh")"
eval "$(sed -n '/^# qt <var>/,/^}/p' "$ROOT/lp/10-deploy.sh")"
NOTFOUND_RE="$(sed -n "s/^NOTFOUND_RE='\(.*\)'$/\1/p" "$ROOT/lp/10-deploy.sh")"; PREFIX=nitrotpmpoc
pass=0; failn=0
t() { if [ "$1" = "$2" ]; then pass=$((pass+1)); echo "PASS $3"; else failn=$((failn+1)); echo "FAIL $3 (got '$1' want '$2')"; fi; }
rm -f "$W/count"; r=0; p=$(UT_MODE=denied2 wait_ssm_online i-1 5 0 2>"$W/e") || r=$?
t "$r:$p:$(grep -c 'AccessDenied for' "$W/e")" "0:Online:2" "wait_ssm_online: AccessDenied twice (logged), then Online"
rm -f "$W/count"; r=0; p=$(UT_MODE=other wait_ssm_online i-1 5 0 2>"$W/e") || r=$?
t "$r:$(cat "$W/count")" "1:1" "wait_ssm_online: any other error stops at once"
rm -f "$W/count"; r=0; p=$(UT_MODE=denied wait_ssm_online i-1 3 0 2>"$W/e") || r=$?
t "$r:$(cat "$W/count")" "1:3" "wait_ssm_online: AccessDenied on every poll -> not Online after n polls (rc 1)"
rm -f "$W/count"; tg=x; RETRY_DENIED_N=3 RETRY_DENIED_SLEEP=0 UT_MODE=denied qt tg aws kms list-resource-tags 2>/dev/null
t "$tg:$(cat "$W/count")" ":3" "qt: AccessDenied retried, then empty (= not tagged Project=P)"
rm -f "$W/count"; tg=x; RETRY_DENIED_SLEEP=0 UT_MODE=notfound qt tg aws kms list-resource-tags
t "$tg:$(cat "$W/count")" ":1" "qt: NotFound -> empty, no retry"
rm -f "$W/count"; tg=x; UT_MODE=ok qt tg aws kms list-resource-tags
t "$tg" "nitrotpmpoc" "qt: value passed through"
rm -f "$W/count"; r=0; ( UT_MODE=other qt tg aws kms list-resource-tags ) 2>/dev/null || r=$?
t "$r" "1" "qt: any other error stops"
echo "cases: $((pass + failn)), failures: $failn"
[ "$failn" = 0 ]
