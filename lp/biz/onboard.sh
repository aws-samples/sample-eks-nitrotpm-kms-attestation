#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/biz/onboard.sh - onboard ONE business image to the NitroTPM node group in one command (run on the ops machine,
# from the repository root, after lp/10-deploy.sh has finished). It only calls the existing scripts
# (ci/sign.sh, ci/seal-secret.sh) and kubectl; it creates nothing besides the cosign signature, the secrets and
# (with --check) a temporary pod.
#
# usage: lp/biz/onboard.sh --app <app> (--tag <tag> | --digest sha256:<hex>) [options]
#   --app <app>            application name written into the signature (lowercase letters, digits, '-'; max 63)
#   --tag <tag>            image tag in the ECR repository (resolved to its digest; the pod always uses the digest)
#   --digest sha256:<hex>  or give the digest directly
#   --repo <name>          ECR repository (default <PREFIX>-demo)
#   --secret <name>        secret the app reads as /v1/secrets/<name> (repeatable). The value is asked for on the
#                          terminal (not echoed) unless --secret <name>=<file> gives a file holding it.
#                          An existing secret is left as it is (use --reseal to overwrite it).
#   --reseal               overwrite secrets that exist already
#   --yaml <file>          where to write the Deployment YAML (default ./<app>.yaml)
#   --namespace <ns>       namespace in the YAML and for --check (default kbdemo)
#   --check                start a temporary pod from the signed image, read every --secret through the key-broker
#                          (prints only the HTTP status, length and sha256), then delete the pod. The image needs
#                          `sh` plus `curl` or `python3`.
# Re-running with the same arguments is safe: an existing signature with the same app and existing secrets are skipped.
set -euo pipefail
LPB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib-lp.sh
source "$LPB_DIR/../lib-lp.sh"
usage() { sed -n '4,26p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

APP=""; TAG=""; DIGEST=""; REPO=""; YAML=""; NS=kbdemo; CHECK=0; RESEAL=0; SECRETS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --app) [ $# -ge 2 ] || usage; APP="$2"; shift 2 ;;
    --tag) [ $# -ge 2 ] || usage; TAG="$2"; shift 2 ;;
    --digest) [ $# -ge 2 ] || usage; DIGEST="$2"; shift 2 ;;
    --repo) [ $# -ge 2 ] || usage; REPO="$2"; shift 2 ;;
    --secret) [ $# -ge 2 ] || usage; SECRETS+=("$2"); shift 2 ;;
    --reseal) RESEAL=1; shift ;;
    --yaml) [ $# -ge 2 ] || usage; YAML="$2"; shift 2 ;;
    --namespace) [ $# -ge 2 ] || usage; NS="$2"; shift 2 ;;
    --check) CHECK=1; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument $1" >&2; usage ;;
  esac
done
[ -n "$APP" ] || usage
[[ "$APP" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || lp_fatal "--app '$APP': lowercase letters, digits, '-', max 63 characters"
[ -n "$TAG" ] || [ -n "$DIGEST" ] || lp_fatal "give --tag or --digest"
[ -z "$TAG" ] || [ -z "$DIGEST" ] || lp_fatal "--tag and --digest exclude each other"
[ -z "$DIGEST" ] || [[ "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || lp_fatal "--digest must look like sha256:<64 hex>"

lp_load_env
lp_gen_config
# shellcheck source=../../infra/lib.sh
source "$LP_ROOT/infra/lib.sh"      # config.env + .state/state.env, log, die
cd "$LP_ROOT"
for c in aws kubectl jq "$COSIGN"; do command -v "$c" >/dev/null 2>&1 || die "$c not found in PATH"; done
[ -n "${SIGN_KEY_ARN:-}" ] && [ -n "${P2_RELEASE_KEY_ARN:-}" ] || die "no SIGN_KEY_ARN / P2_RELEASE_KEY_ARN in .state/state.env: run lp/10-deploy.sh first (from this directory)"
[ -s broker/cosign.pub ] || die "broker/cosign.pub missing: run lp/10-deploy.sh first"
REPO="${REPO:-$PREFIX-demo}"; REG="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"; NG="$NODEGROUP_NAME"
YAML="${YAML:-./$APP.yaml}"
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$'

# validate the secrets before touching anything
for s in ${SECRETS[@]+"${SECRETS[@]}"}; do
  n="${s%%=*}"
  [[ "$n" =~ $NAME_RE ]] || die "--secret '$n': letters, digits, '.', '_', '-' (max 128), no '/'"
  case "$n" in p2-*) die "--secret '$n': give the name the app reads (without 'p2-'); the script adds the prefix" ;; esac
  if [ "$s" != "$n" ]; then f="${s#*=}"; [ -s "$f" ] || die "--secret $n=$f: file missing or empty"; fi
done

# ---- 1. digest -----------------------------------------------------------------------------------------------
if [ -n "$TAG" ]; then
  DIGEST=$(aws ecr describe-images --repository-name "$REPO" --image-ids "imageTag=$TAG" --query 'imageDetails[0].imageDigest' --output text 2>/dev/null) \
    || die "image $REPO:$TAG not found in $REG (push it first)"
fi
aws ecr describe-images --repository-name "$REPO" --image-ids "imageDigest=$DIGEST" >/dev/null 2>&1 || die "image $REPO@$DIGEST not found in $REG"
REF="$REG/$REPO@$DIGEST"
log "1/4 image $REF${TAG:+ (tag $TAG)}"

# ---- 2. signature ---------------------------------------------------------------------------------------------
sig_app() {   # prints the app of a valid signature of $REF (empty if none)
  local d out
  d=$(mktemp -d)
  printf '{"auths":{"%s":{"auth":"%s"}}}\n' "$REG" "$(printf 'AWS:%s' "$(aws ecr get-login-password)" | base64 | tr -d '\n')" > "$d/config.json"
  out=$(DOCKER_CONFIG="$d" "$COSIGN" verify --key broker/cosign.pub --insecure-ignore-tlog=true "$REF" 2>/dev/null) || out=""
  rm -rf "$d"
  [ -z "$out" ] || jq -r '[.[].optional.app // empty] | unique | join(",")' <<< "$out"
}
have=$(sig_app)
if [ "$have" = "$APP" ]; then
  log "2/4 SKIP signature: already signed with app=$APP"
elif [ -n "$have" ]; then
  die "the image is already signed with app=$have; one image belongs to one app (build a separate image for app=$APP)"
else
  ci/sign.sh "$REF" "$APP"
  [ "$(sig_app)" = "$APP" ] || die "signature check after signing failed (cosign verify with broker/cosign.pub does not give app=$APP)"
  log "2/4 signed with app=$APP and verified with broker/cosign.pub"
fi

# ---- 3. secrets -----------------------------------------------------------------------------------------------
declare -A EXPECT=()   # name -> sha256 of the plaintext sealed in this run (for --check)
TMPS=()
cleanup_tmp() { local f; for f in ${TMPS[@]+"${TMPS[@]}"}; do [ -f "$f" ] && { shred -u "$f" 2>/dev/null || rm -f "$f"; }; done; }
trap cleanup_tmp EXIT
if [ "${#SECRETS[@]}" -eq 0 ]; then log "3/4 no --secret given: nothing to seal"; fi
for s in ${SECRETS[@]+"${SECRETS[@]}"}; do
  n="${s%%=*}"; sid="$PREFIX/p2-$n"
  if [ "$RESEAL" = 0 ] && aws secretsmanager describe-secret --secret-id "$sid" >/dev/null 2>&1; then
    log "3/4 SKIP secret $n: $sid exists (--reseal overwrites it; it must have been sealed for app=$APP, --check shows it)"
    continue
  fi
  if [ "$s" != "$n" ]; then pt="${s#*=}"
  else
    [ -t 0 ] || die "secret $n: no terminal to ask for the value; use --secret $n=<file>"
    pt=$(umask 077; mktemp "$STATE/.pt.XXXXXX"); TMPS+=("$pt")
    read -rs -p "value of $n (not echoed): " v1; echo >&2
    read -rs -p "again: " v2; echo >&2
    [ "$v1" = "$v2" ] || die "secret $n: the two values differ"
    [ -n "$v1" ] || die "secret $n: empty value"
    printf '%s' "$v1" > "$pt"; unset v1 v2
  fi
  EXPECT[$n]=$( { sha256sum 2>/dev/null || shasum -a 256; } < "$pt" | cut -d' ' -f1)
  SEAL_KEY_ARN="$P2_RELEASE_KEY_ARN" ci/seal-secret.sh "p2-$n" "$APP" "$pt"
  log "3/4 sealed $n for app=$APP (sha256 of the value ${EXPECT[$n]:0:12}...)"
done
cleanup_tmp

# ---- 4. Deployment YAML ---------------------------------------------------------------------------------------
cat > "$YAML" <<EOF
# generated by lp/biz/onboard.sh for app=$APP; add your command / env / resources / ports, keep the rest.
apiVersion: apps/v1
kind: Deployment
metadata: {name: $APP, namespace: $NS, labels: {project: $PREFIX, app: $APP}}
spec:
  replicas: 1
  selector: {matchLabels: {app: $APP}}
  template:
    metadata: {labels: {project: $PREFIX, app: $APP}}
    spec:
      nodeSelector: {nitrotpm: "true", eks.amazonaws.com/nodegroup: $NG}       # only the NitroTPM node group
      tolerations: [{key: nitrotpm, operator: Equal, value: "true", effect: NoSchedule}]
      containers:
      - name: app
        image: $REF   # the signed digest; a new build = new digest = sign again
        # read secrets at start-up: GET http://localhost/v1/secrets/<name> on the unix socket /kb/broker.sock
        volumeMounts:
        - {name: kb, mountPath: /kb, readOnly: true}
      volumes:
      - {name: kb, hostPath: {path: /run/key-broker/sock, type: Directory}}
EOF
log "4/4 wrote $YAML (kubectl apply -f $YAML)"
[ "$(kubectl get ns "$NS" -o jsonpath='{.metadata.labels.key-broker-client}' 2>/dev/null || true)" = true ] \
  || log "WARNING: namespace $NS is missing or not labelled key-broker-client=true (use kbdemo, or label yours as in k8s/guardrails.yaml)"

# ---- --check --------------------------------------------------------------------------------------------------
[ "$CHECK" = 1 ] || { log "done (add --check to read the secrets once through the key-broker)"; exit 0; }
[ "${#SECRETS[@]}" -gt 0 ] || die "--check needs at least one --secret"
POD="$APP-kbcheck"
kdel() { kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap 'cleanup_tmp; kdel' EXIT
kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=true >/dev/null
cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $POD, namespace: $NS, labels: {project: $PREFIX, role: kb-check}}
spec:
  nodeSelector: {nitrotpm: "true", eks.amazonaws.com/nodegroup: $NG}
  tolerations: [{key: nitrotpm, operator: Equal, value: "true", effect: NoSchedule}]
  terminationGracePeriodSeconds: 1
  restartPolicy: Never
  containers:
  - name: app
    image: $REF
    command: ["sh", "-c", "sleep 600"]
    volumeMounts:
    - {name: kb, mountPath: /kb, readOnly: true}
  volumes:
  - {name: kb, hostPath: {path: /run/key-broker/sock, type: Directory}}
EOF
kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout=300s >/dev/null || die "check pod $POD not Ready (kubectl -n $NS describe pod $POD)"
# shellcheck disable=SC2016
READ='n="$1"
if command -v curl >/dev/null 2>&1; then
  code=$(curl -s -o /tmp/kb.out -w "%{http_code}" --unix-socket /kb/broker.sock "http://localhost/v1/secrets/$n")
elif command -v python3 >/dev/null 2>&1; then
  code=$(python3 -c "
import socket,sys
s=socket.socket(socket.AF_UNIX); s.connect(\"/kb/broker.sock\")
s.sendall((\"GET /v1/secrets/%s HTTP/1.0\r\nHost: localhost\r\n\r\n\" % sys.argv[1]).encode())
d=b\"\"
while True:
    b=s.recv(65536)
    if not b: break
    d+=b
h,_,body=d.partition(b\"\r\n\r\n\"); open(\"/tmp/kb.out\",\"wb\").write(body); print(h.split()[1].decode())" "$n")
else echo "NOCLIENT"; exit 0; fi
len=$(wc -c < /tmp/kb.out | tr -d " ")
if [ "$code" = 200 ]; then sum=$( (sha256sum 2>/dev/null || python3 -c "import hashlib,sys;print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())") < /tmp/kb.out | cut -d" " -f1)
  echo "$code $len $sum"
else echo "$code $len $(head -c 300 /tmp/kb.out | tr -d "\n")"; fi
rm -f /tmp/kb.out'
bad=0
for s in "${SECRETS[@]}"; do
  n="${s%%=*}"
  r=$(kubectl -n "$NS" exec "$POD" -- sh -c "$READ" sh "$n" 2>&1 | tail -1) || true
  case "$r" in
    NOCLIENT) die "the image has neither curl nor python3: check from your application's log instead" ;;
    "200 "*) sum=${r##* }
      if [ -n "${EXPECT[$n]:-}" ] && [ "${EXPECT[$n]}" != "$sum" ]; then log "CHECK $n: 200 but sha256 ${sum:0:12}... differs from the sealed value ${EXPECT[$n]:0:12}..."; bad=1
      else log "CHECK $n: 200, ${r#200 }"; fi ;;
    *) log "CHECK $n: FAILED: $r"; bad=1 ;;
  esac
done
kdel
[ "$bad" = 0 ] || die "check failed (see lp/README-lp.md 3.6 for the reasons)"
log "check passed: the signed image app=$APP reads every secret through the key-broker on the NitroTPM node"
