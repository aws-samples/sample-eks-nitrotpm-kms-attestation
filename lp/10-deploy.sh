#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/10-deploy.sh - idempotent, resumable deployment of phase 2 (Attestable EKS node AMI + host key-broker) on the
# existing EKS cluster, run on the ops machine with ONLY the <PREFIX>-ops policy (no admin rights).
#   lp/10-deploy.sh [--dry-run] [--from <step>] [--only <step>] [--force]
#   --dry-run      probe every step with read-only calls and print the plan (SKIP / CREATE / FIX / RESUME); changes nothing
#   --from <step>  start at <step> (earlier steps are not looked at)
#   --only <step>  run just that step          --force   with --only smoke: run the smoke test again
# Steps, in order:
#   sign-key       KMS signing key alias/<P>-sign (ECC P-256), exports broker/cosign.pub        [infra/50-kms.sh sign]
#   ecr            ECR repo <P>-demo, immutable tags except cosign .sig tags
#   vendor         crictl (manual download, lp/vendor/) -> sha256 check -> OCI artifact tag vendor-crictl-<ver> in <P>-demo, with
#                  the AWS CLI only (the build host reads it from there; no GitHub access needed anywhere)
#   copy-ami       private copy of the official EKS AL2023 AMI (source for the image build)
#   builder        build host <P>-p2-builder (role with the permissions boundary)               [phase2/build/10-builder.sh]
#   demo-images    docker build + push of wallet/web/unsigned ON THE BUILDER (ops has no docker/internet)
#   sign           cosign sign wallet (app=wallet) and web (app=web) with the KMS key, on the ops machine [ci/sign.sh]
#   source-volume  EKS source volume attached to the builder                                    [phase2/build/35-source-volume.sh]
#   build          KIWI build of the prod image on the builder; polled                           [phase2/build/40-build-eks.sh]
#   upload         dd the raw image to an EBS volume, snapshot, register AMI; polled              [phase2/build/30-upload-example.sh]
#   node-role      node role <P>-p2-node-role (boundary) + EC2_LINUX access entry               [phase2/build/60-node-role.sh]
#   nodegroup      launch template + managed node group NODEGROUP_NAME (default <P>-p2-prod) with NODEGROUP_LABELS;
#                  waits ACTIVE + node Ready                                                      [phase2/build/55-nodegroup-prod.sh]
#   verify-pcr     console evidence of the node: PCR4/7/12/13 must equal the build-time reference
#   release-key    KMS release key alias/<P>-p2-release (PCR4+12+13, node role, VPC binding)       [phase2/build/70-release-key.sh]
#   node-role-kms  node role again: kms:Decrypt on the release key
#   ns             namespace kbdemo (label project=<P>) + guardrails                              [k8s/guardrails.yaml]
#   seal           demo secrets <P>/p2-wallet (app=wallet) and <P>/p2-web (app=web)               [ci/seal-secret.sh]
#   smoke          signed wallet gets p2-wallet; unsigned 403 unsigned; web->wallet 403 kms-denied
#   stop-builder   stop the build host (not terminate: the source volume stays attached)
# Each step: probe the real state -> SKIP (already right) | FIX (exists but wrong/unrecorded) | CREATE | RESUME (a long job
# is already running: wait for it, do not restart it). Results go to .state/state.env. A second run changes nothing.
# On failure the script says which step stopped; fix the cause and run with --from <step> (or just run again).
# Config: lp/lp.env (see lp/lp.env.example). Needs: AWS CLI v2, kubectl, jq, cosign 2.6.x (lp/00-env-check.sh checks).
set -euo pipefail
LPD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$LPD/lib-lp.sh"
STEPS="sign-key ecr vendor copy-ami builder demo-images sign source-volume build upload node-role nodegroup verify-pcr release-key node-role-kms ns seal smoke stop-builder"
DRY=0; FROM=""; ONLY=""; FORCE=0
usage() { sed -n '4,8p' "$0" | sed 's/^# \{0,1\}//'; echo "steps: $STEPS"; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --from) [ $# -ge 2 ] || usage; FROM="$2"; shift 2 ;;
    --only) [ $# -ge 2 ] || usage; ONLY="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument $1" >&2; usage ;;
  esac
done
valid_step() { case " $STEPS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
[ -z "$FROM" ] || valid_step "$FROM" || { echo "unknown step '$FROM'" >&2; usage; }
[ -z "$ONLY" ] || valid_step "$ONLY" || { echo "unknown step '$ONLY'" >&2; usage; }
[ -z "$FROM" ] || [ -z "$ONLY" ] || { echo "--from and --only exclude each other" >&2; usage; }
[ "$FORCE" = 0 ] || [ "$ONLY" = smoke ] || { echo "--force only works with --only smoke" >&2; usage; }

lp_load_env
lp_gen_config
source "$LP_ROOT/infra/lib.sh"      # config.env + .state/state.env, log, die, state_set, tags
SS="$ROOT/phase2/build/ssm-run.sh"
REG="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"
NG="$NODEGROUP_NAME"; BROLE="$PREFIX-p2-builder-role"; NROLE="$PREFIX-p2-node-role"; DEMO_REPO_NAME="$PREFIX-demo"
# ENABLE_SSM (lp.env) selects the KIWI profile: false = prod (no operator access), true = lab (+ amazon-ssm-agent).
# The profile the image / AMI were made with is recorded (LP_BUILD_PROFILE / LP_AMI_PROFILE); a change rebuilds.
if [ "$ENABLE_SSM" = true ]; then BUILD_PROFILE=lab; BUILD_VAR=ssm; else BUILD_PROFILE=prod; BUILD_VAR=prod; fi
UP_PFX="$PREFIX-p2-eks-$BUILD_VAR"
SECRETS="p2-wallet:wallet p2-web:web"
P_RESULT=""; P_MSG=""; BOUT=""; CURRENT_STEP=""
NOTFOUND_RE='NotFound|NoSuchEntity|does not exist|ResourceNotFound|ParameterNotFound|InvalidLaunchTemplate'

# ---- helpers -----------------------------------------------------------------------------------------------
reload_state() { set -a; [ -f "$STATE/state.env" ] && . "$STATE/state.env"; set +a; }
sset() { [ "$DRY" = 1 ] || state_set "$1" "$2"; }
# q <var> <command...>: store stdout in <var>; "" if the resource does not exist ("None" too); die on any other error
q() {
  local __v="$1" __o __rc=0; shift
  __o=$("$@" 2>"$STATE/.q.err") || __rc=$?
  if [ "$__rc" -ne 0 ]; then
    if grep -qE "$NOTFOUND_RE" "$STATE/.q.err"; then __o=""
    else die "$* -> $(tr '\n' ' ' < "$STATE/.q.err" | cut -c1-400)"; fi
  fi
  [ "$__o" = None ] && __o=""
  printf -v "$__v" '%s' "$__o"
}
# qt <var> <command...>: like q, for a TAG READ of a resource that might not be ours. The ops policy lets ops read the
# tags of a KMS key only when the key carries Project=<P> (ReadKmsOwn), so AccessDenied here means "not tagged Project=<P>":
# <var> = "" and the caller refuses the resource. A new key's tag needs a few seconds to count for aws:ResourceTag, so
# AccessDenied is retried first (RETRY_DENIED_N x RETRY_DENIED_SLEEP, default 10 x 6 s, logged; RETRY_DENIED_N=1: no retry).
qt() {
  local __v="$1" __o __rc __i=1 __n="${RETRY_DENIED_N:-10}"; shift
  while :; do
    __rc=0; __o=$("$@" 2>"$STATE/.q.err") || __rc=$?
    [ "$__rc" -ne 0 ] && [ "$__i" -lt "$__n" ] && grep -qE 'AccessDenied|not authorized' "$STATE/.q.err" || break
    log "AccessDenied for '$1 $2 $3' - tag authorization of a new resource can take a few seconds; retry $__i/$((__n - 1)) in ${RETRY_DENIED_SLEEP:-6}s"
    __i=$((__i + 1)); sleep "${RETRY_DENIED_SLEEP:-6}"
  done
  if [ "$__rc" -ne 0 ]; then
    if grep -qE "$NOTFOUND_RE" "$STATE/.q.err"; then __o=""
    elif grep -qE 'AccessDenied|not authorized' "$STATE/.q.err"; then log "$1 $2 $3: AccessDenied - not readable for ops, i.e. not tagged Project=$PREFIX"; __o=""
    else die "$* -> $(tr '\n' ' ' < "$STATE/.q.err" | cut -c1-400)"; fi
  fi
  [ "$__o" = None ] && __o=""
  printf -v "$__v" '%s' "$__o"
}
isarn() { [[ "$1" == arn:aws:* ]]; }
b64() { base64 < "$1" | tr -d '\n'; }
lower() { tr '[:upper:]' '[:lower:]'; }
HEX96='^[0-9a-f]{96}$'
ZERO96=$(printf '0%.0s' $(seq 1 96))

# build host helpers ----------------------------------------------------------------------------------------
builder_state() {   # prints the instance state of the build host, "" if none
  local s=""
  [ -n "${P2_BUILDER_ID:-}" ] || { echo ""; return 0; }
  q s aws ec2 describe-instances --instance-ids "$P2_BUILDER_ID" --query 'Reservations[0].Instances[0].State.Name' --output text
  echo "$s"
}
builder_running() { [ "$(builder_state)" = running ]; }
need_builder() {
  local s p=""
  s=$(builder_state)
  [ "$s" = running ] || die "build host ${P2_BUILDER_ID:-?} is '${s:-absent}', not running (run: lp/10-deploy.sh --only builder)"
  q p aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$P2_BUILDER_ID" --query 'InstanceInformationList[0].PingStatus' --output text
  [ "$p" = Online ] || die "build host $P2_BUILDER_ID is not SSM Online (is '${p:-unknown}')"
}
bsh() { local rc=0; BOUT=$(sh "$SS" "$P2_BUILDER_ID" "$1" "${2:-8}" 2>&1) || rc=$?; return $rc; }
bsh_cmd() {   # bsh_cmd '<script text>' [polls]
  local f rc=0; f=$(mktemp); printf '%s\n' "$1" > "$f"; bsh "$f" "${2:-8}" || rc=$?; rm -f "$f"; return $rc
}
# remote_status <done-file|-> <pgrep pattern> <log file>: sets R_DONE (rc|none|?), R_ALIVE (0|1), R_LOG (last lines)
remote_status() {
  local rc=0
  bsh_cmd "if [ '$1' != - ] && [ -f '$1' ]; then echo LP_DONE=\$(cat '$1'); else echo LP_DONE=none; fi
if pgrep -f '$2' >/dev/null 2>&1; then echo LP_ALIVE=1; else echo LP_ALIVE=0; fi
tail -n 4 '$3' 2>/dev/null | sed 's/^/LP_LOG /'" 8 || rc=$?
  R_DONE=$(sed -n 's/^LP_DONE=//p' <<< "$BOUT" | tail -1); R_ALIVE=$(sed -n 's/^LP_ALIVE=//p' <<< "$BOUT" | tail -1)
  R_LOG=$(sed -n 's/^LP_LOG //p' <<< "$BOUT")
  [ -n "$R_ALIVE" ] || die "cannot query the build host (ssm-run rc=$rc): $(tail -n 5 <<< "$BOUT")"
}
# poll_remote <done-file|-> <pgrep pattern> <log> <timeout s> <label> <finished-test-cmd or ''>
#   waits until the done file exists (returns its content in R_DONE) or the process is gone without a result
poll_remote() {
  local t0=$SECONDS
  while :; do
    remote_status "$1" "$2" "$3"
    if [ "$R_DONE" != none ]; then return 0; fi
    if [ "$R_ALIVE" = 0 ]; then return 1; fi
    log "$5: running ($(( (SECONDS - t0) / 60 )) min); last log: $(tail -n 1 <<< "$R_LOG" | cut -c1-160)"
    [ $((SECONDS - t0)) -lt "$4" ] || die "$5: still running after $(( $4 / 60 )) min; run lp/10-deploy.sh again to keep waiting"
    sleep 30
  done
}

prod_ready() {   # 0 if the prod AMI is recorded and available
  local st=""
  [ -n "${P2_PROD_AMI:-}" ] || return 1
  [ "${LP_AMI_PROFILE:-prod}" = "$BUILD_PROFILE" ] || return 1   # ENABLE_SSM changed: a new AMI is needed
  q st aws ec2 describe-images --image-ids "$P2_PROD_AMI" --query 'Images[0].State' --output text
  [ "$st" = available ]
}
# --dry-run only: the steps after build/upload cannot see the AMI that does not exist yet; when ENABLE_SSM no longer
# matches the recorded AMI profile they report what the real run will do after upload (the real run probes them afterwards)
profile_pending() { [ "$DRY" = 1 ] && [ -n "${P2_PROD_AMI:-}" ] && [ "${LP_AMI_PROFILE:-prod}" != "$BUILD_PROFILE" ]; }
demo_digest() {   # demo_digest <variant>: prints "sha256:...<TAB>mediaType" or nothing
  local d=""
  q d aws ecr describe-images --repository-name "$DEMO_REPO_NAME" --image-ids "imageTag=$1" \
      --query 'imageDetails[0].[imageDigest,imageManifestMediaType]' --output text
  echo "$d"
}
mt_ok() { case "$1" in application/vnd.docker.distribution.manifest.v2+json|application/vnd.oci.image.manifest.v1+json) return 0 ;; *) return 1 ;; esac; }
demo_ready() {   # 0 if wallet, web, unsigned all exist as single image manifests
  local v d
  for v in wallet web unsigned; do d=$(demo_digest "$v"); [ -n "$d" ] || return 1; done
  return 0
}
ecr_auth() {   # registry credentials for cosign (no docker needed): DOCKER_CONFIG=$STATE/docker-config
  local d="$STATE/docker-config"
  mkdir -p "$d"
  printf '{"auths":{"%s":{"auth":"%s"}}}\n' "$REG" "$(printf 'AWS:%s' "$(aws ecr get-login-password)" | base64 | tr -d '\n')" > "$d/config.json"
  chmod 600 "$d/config.json"; export DOCKER_CONFIG="$d"
}
# kubectl: kq <var> <kubectl args...> like q(): "" on NotFound, die (or empty in --dry-run) otherwise
kq() {
  local __v="$1" __o __rc=0; shift
  __o=$(kubectl "$@" 2>"$STATE/.q.err") || __rc=$?
  if [ "$__rc" -ne 0 ]; then
    if grep -q 'NotFound' "$STATE/.q.err"; then __o=""
    elif [ "$DRY" = 1 ]; then __o=""; KUBE_ERR="$(tr '\n' ' ' < "$STATE/.q.err" | cut -c1-200)"
    else die "kubectl $* -> $(tr '\n' ' ' < "$STATE/.q.err" | cut -c1-400)"; fi
  fi
  printf -v "$__v" '%s' "$__o"
}
KUBE_ERR=""

# ====================================================================================================== sign-key
probe_sign_key() {
  local al="alias/$PREFIX-sign" kid="" tg="" arn=""
  q kid aws kms describe-key --key-id "$al" --query KeyMetadata.KeyId --output text
  if [ -z "$kid" ]; then P_RESULT=CREATE; P_MSG="KMS key $al absent: create (ECC_NIST_P256 SIGN_VERIFY, tag Project=$PREFIX), export broker/cosign.pub"; return; fi
  qt tg aws kms list-resource-tags --key-id "$kid" --query "Tags[?TagKey=='Project'].TagValue | [0]" --output text
  [ "$tg" = "$PREFIX" ] || die "$al exists but its key is not tagged Project=$PREFIX (not ours; refusing to use it)"
  q arn aws kms describe-key --key-id "$kid" --query KeyMetadata.Arn --output text
  if [ "${SIGN_KEY_ARN:-}" != "$arn" ]; then P_RESULT=FIX; P_MSG="$al exists ($arn) but is not recorded in state; record it and export broker/cosign.pub"; return; fi
  if [ ! -s "$ROOT/broker/cosign.pub" ]; then P_RESULT=FIX; P_MSG="broker/cosign.pub missing; export it from $al"; return; fi
  if [ "$DRY" = 1 ] || cmp -s <("$COSIGN" public-key --key "awskms:///$arn" 2>/dev/null) "$ROOT/broker/cosign.pub"; then
    P_RESULT=SKIP; P_MSG="$al ($arn), broker/cosign.pub matches"
  else P_RESULT=FIX; P_MSG="broker/cosign.pub differs from the public key of $al; re-export"; fi
}
do_sign_key() { bash "$ROOT/infra/50-kms.sh" sign; reload_state; }

# ====================================================================================================== ecr
MUT=IMMUTABLE_WITH_EXCLUSION; MUT_EXCL='filterType=WILDCARD,filter=sha256-*.sig'
probe_ecr() {
  local cur="" arn="" tg=""
  q cur aws ecr describe-repositories --repository-names "$DEMO_REPO_NAME" \
      --query 'repositories[0].[imageTagMutability,join(`,`,imageTagMutabilityExclusionFilters[].filter || `[]`)]' --output text
  if [ -z "$cur" ]; then P_RESULT=CREATE; P_MSG="repository $DEMO_REPO_NAME absent: create ($MUT, tag Project=$PREFIX)"; return; fi
  q arn aws ecr describe-repositories --repository-names "$DEMO_REPO_NAME" --query 'repositories[0].repositoryArn' --output text
  q tg aws ecr list-tags-for-resource --resource-arn "$arn" --query "tags[?Key=='Project'].Value | [0]" --output text
  [ "$tg" = "$PREFIX" ] || die "repository $DEMO_REPO_NAME is not tagged Project=$PREFIX (not ours)"
  if [ "$cur" = "$MUT	sha256-*.sig" ] && [ "${DEMO_REPO:-}" = "$REG/$DEMO_REPO_NAME" ]; then P_RESULT=SKIP; P_MSG="repository $DEMO_REPO_NAME ($cur)"
  else P_RESULT=FIX; P_MSG="repository $DEMO_REPO_NAME exists with '$cur' / state not recorded: set $MUT and record"; fi
}
do_ecr() {
  local cur=""
  q cur aws ecr describe-repositories --repository-names "$DEMO_REPO_NAME" --query 'repositories[0].repositoryName' --output text
  if [ -z "$cur" ]; then
    aws ecr create-repository --repository-name "$DEMO_REPO_NAME" --image-tag-mutability "$MUT" \
      --image-tag-mutability-exclusion-filters "$MUT_EXCL" --tags "Key=Project,Value=$PREFIX" --query repository.repositoryUri --output text >&2
  else
    aws ecr put-image-tag-mutability --repository-name "$DEMO_REPO_NAME" --image-tag-mutability "$MUT" \
      --image-tag-mutability-exclusion-filters "$MUT_EXCL" >/dev/null
  fi
  state_set DEMO_REPO "$REG/$DEMO_REPO_NAME"
}

# ====================================================================================================== vendor
# crictl is not in the AL2023 repositories and the build host must not need GitHub. You download two files by hand
# (lp/vendor/crictl-<ver>-linux-amd64.tar.gz and its .sha256, see START-HERE.md / lp/README-lp.md) and this step puts the tarball
# into your own ECR repo <P>-demo as an OCI artifact (tag vendor-crictl-<ver>, one layer = the tarball). The ops
# machine needs only the ECR permissions it already has; the build host reads the layer back (phase2/build/40-build-eks.sh).
V_FILE="crictl-$CRICTL_VERSION-linux-amd64.tar.gz"; V_TAG="vendor-crictl-$CRICTL_VERSION"
V_DIR="$LPD/vendor"; V_URL="https://github.com/kubernetes-sigs/cri-tools/releases/tag/$CRICTL_VERSION"
V_SHA=""; V_LOCAL=""
V_CONFIG_BLOB='{}'; V_CONFIG_DIGEST="sha256:44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a"   # sha256 of the 2 bytes "{}"
V_MAXPART=10485760
v_sha_of() { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -d' ' -f1; }
v_missing_msg() {
  echo "crictl $CRICTL_VERSION is missing in lp/vendor/ ($1). Download these two files manually (any machine with internet) from"
  echo "  $V_URL"
  echo "  (Assets: $V_FILE  and  $V_FILE.sha256)"
  echo "and copy both into $V_DIR/ on this machine. The build host never contacts GitHub; the tarball goes through your ECR repo $DEMO_REPO_NAME."
}
v_check_local() {   # sets V_SHA (expected, from the .sha256 file), V_LOCAL (sha256 of the tarball); dies with instructions if a file is missing / differs
  local f="$V_DIR/$V_FILE" s="$V_DIR/$V_FILE.sha256"
  [ -s "$s" ] || die "$(v_missing_msg "$V_FILE.sha256 not found")"
  V_SHA=$(cut -d' ' -f1 < "$s")
  [[ "$V_SHA" =~ ^[0-9a-f]{64}$ ]] || die "$s does not start with a sha256 (64 hex characters)"
  [ -s "$f" ] || die "$(v_missing_msg "$V_FILE not found")"
  V_LOCAL=$(v_sha_of "$f")
  [ "$V_LOCAL" = "$V_SHA" ] || die "lp/vendor/$V_FILE has sha256 $V_LOCAL, but $V_FILE.sha256 says $V_SHA: download both files again from $V_URL"
}
v_remote_layer() {   # prints the layer digest(s) of the manifest behind tag $V_TAG ("" if the tag is absent); "ERR..." if it is not a single-layer OCI artifact
  local mf=""
  q mf aws ecr batch-get-image --repository-name "$DEMO_REPO_NAME" --image-ids "imageTag=$V_TAG" \
      --accepted-media-types application/vnd.oci.image.manifest.v1+json --query 'images[0].imageManifest' --output text
  [ -n "$mf" ] || { echo ""; return 0; }
  jq -r 'if (.layers | length) == 1 then .layers[0].digest else "ERR layers=\(.layers | length)" end' <<< "$mf" 2>/dev/null || echo "ERR unparsable manifest"
}
probe_vendor() {
  local have=""
  if prod_ready; then P_RESULT=SKIP; P_MSG="not needed: prod AMI $P2_PROD_AMI exists"; return; fi
  v_check_local
  have=$(v_remote_layer)
  if [ "$have" = "sha256:$V_SHA" ]; then
    if [ "${CRICTL_ECR_REF:-}" = "$REG/$DEMO_REPO_NAME:$V_TAG" ]; then P_RESULT=SKIP; P_MSG="$DEMO_REPO_NAME:$V_TAG holds $V_FILE (layer sha256:${V_SHA:0:16}...), recorded"
    else P_RESULT=FIX; P_MSG="$DEMO_REPO_NAME:$V_TAG already holds $V_FILE (layer digest == sha256 file); record it"; fi
  elif [ -n "$have" ]; then die "$DEMO_REPO_NAME:$V_TAG exists but its layer is '$have', not sha256:$V_SHA (tags are immutable: delete that image with ecr batch-delete-image, then run again)"
  else P_RESULT=CREATE; P_MSG="push lp/vendor/$V_FILE (sha256 ${V_SHA:0:16}..., verified) as OCI artifact $DEMO_REPO_NAME:$V_TAG (aws ecr layer upload, parts <= 10 MiB)"; fi
}
v_upload_blob() {   # v_upload_blob <file> <sha256:digest>: upload one layer with the ECR layer-upload API (skip if the registry has it)
  local f="$1" dg="$2" av="" uid="" ps="" size td off n pf last psz
  q av aws ecr batch-check-layer-availability --repository-name "$DEMO_REPO_NAME" --layer-digests "$dg" --query 'layers[0].layerAvailability' --output text
  if [ "$av" = AVAILABLE ]; then log "layer $dg already in $DEMO_REPO_NAME"; return 0; fi
  size=$(wc -c < "$f" | tr -d ' ')
  read -r uid ps < <(aws ecr initiate-layer-upload --repository-name "$DEMO_REPO_NAME" --query '[uploadId,partSize]' --output text) || die "initiate-layer-upload failed"
  [ -n "$uid" ] || die "initiate-layer-upload returned no upload id"
  ps=${ps:-$V_MAXPART}; [[ "$ps" =~ ^[0-9]+$ ]] || ps=$V_MAXPART; [ "$ps" -le "$V_MAXPART" ] || ps=$V_MAXPART
  td=$(mktemp -d); off=0; n=0
  split -b "$ps" "$f" "$td/p."
  for pf in $(ls "$td" | LC_ALL=C sort); do
    psz=$(wc -c < "$td/$pf" | tr -d ' '); last=$((off + psz - 1))
    aws ecr upload-layer-part --repository-name "$DEMO_REPO_NAME" --upload-id "$uid" --part-first-byte "$off" --part-last-byte "$last" \
        --layer-part-blob "fileb://$td/$pf" --query lastByteReceived --output text >/dev/null \
      || { rm -rf "$td"; die "upload-layer-part $n ($off-$last) failed"; }
    off=$((last + 1)); n=$((n + 1))
  done
  rm -rf "$td"
  [ "$off" = "$size" ] || die "uploaded $off bytes of $size"
  aws ecr complete-layer-upload --repository-name "$DEMO_REPO_NAME" --upload-id "$uid" --layer-digests "$dg" --query layerDigest --output text >/dev/null \
    || die "complete-layer-upload for $dg failed"
  log "layer $dg uploaded ($size bytes in $n part(s))"
}
do_vendor() {
  local f="$V_DIR/$V_FILE" size m cf have
  v_check_local
  size=$(wc -c < "$f" | tr -d ' ')
  have=$(v_remote_layer)
  if [ "$have" != "sha256:$V_SHA" ]; then
    [ -z "$have" ] || die "$DEMO_REPO_NAME:$V_TAG exists with a different layer ($have)"
    cf=$(mktemp); printf '%s' "$V_CONFIG_BLOB" > "$cf"
    [ "$(v_sha_of "$cf")" = "${V_CONFIG_DIGEST#sha256:}" ] || { rm -f "$cf"; die "internal error: config blob digest"; }
    v_upload_blob "$f" "sha256:$V_SHA"
    v_upload_blob "$cf" "$V_CONFIG_DIGEST"
    m=$(mktemp)
    jq -n --arg d "sha256:$V_SHA" --argjson s "$size" --arg t "$V_FILE" --arg cd "$V_CONFIG_DIGEST" '{
        schemaVersion: 2, mediaType: "application/vnd.oci.image.manifest.v1+json", artifactType: "application/vnd.nitrotpmpoc.crictl.v1",
        config: {mediaType: "application/vnd.oci.empty.v1+json", digest: $cd, size: 2},
        layers: [{mediaType: "application/vnd.oci.image.layer.v1.tar+gzip", digest: $d, size: $s, annotations: {"org.opencontainers.image.title": $t}}]}' > "$m"
    if ! aws ecr put-image --repository-name "$DEMO_REPO_NAME" --image-manifest "file://$m" \
           --image-manifest-media-type application/vnd.oci.image.manifest.v1+json --image-tag "$V_TAG" --query image.imageId.imageDigest --output text 2>"$STATE/.vendor.err"; then
      if grep -q ImageAlreadyExists "$STATE/.vendor.err"; then
        have=$(v_remote_layer)
        [ "$have" = "sha256:$V_SHA" ] || { rm -f "$cf" "$m"; die "$DEMO_REPO_NAME:$V_TAG was created meanwhile with a different layer ($have)"; }
        log "tag $V_TAG already exists with the same layer (created by a parallel run): ok"
      else rm -f "$cf" "$m"; die "put-image $V_TAG failed: $(tr '\n' ' ' < "$STATE/.vendor.err" | cut -c1-400)"; fi
    fi
    rm -f "$cf" "$m"
    have=$(v_remote_layer)
    [ "$have" = "sha256:$V_SHA" ] || die "after put-image the layer of $DEMO_REPO_NAME:$V_TAG is '$have', expected sha256:$V_SHA"
  fi
  state_set CRICTL_ECR_REF "$REG/$DEMO_REPO_NAME:$V_TAG"; reload_state
}

# ====================================================================================================== copy-ami
copy_name() {   # sets SRC_AMI SRC_NAME COPY_NAME from the official SSM parameter
  q SRC_AMI aws ssm get-parameter --name "/aws/service/eks/optimized-ami/$K8S_VERSION/amazon-linux-2023/x86_64/standard/recommended/image_id" --query Parameter.Value --output text
  [[ "$SRC_AMI" == ami-* ]] || die "official EKS AMI parameter for $K8S_VERSION not found"
  q SRC_NAME aws ec2 describe-images --image-ids "$SRC_AMI" --query 'Images[0].Name' --output text
  COPY_NAME="$PREFIX-copy-$SRC_NAME"
}
probe_copy_ami() {
  local st="" id="" pj=""
  if [ -n "${COPY_AMI_ID:-}" ]; then
    q st aws ec2 describe-images --image-ids "$COPY_AMI_ID" --query 'Images[0].State' --output text
    if [ "$st" = available ]; then P_RESULT=SKIP; P_MSG="$COPY_AMI_ID available"; return; fi
  fi
  copy_name
  q id aws ec2 describe-images --owners self --filters "Name=name,Values=$COPY_NAME" --query 'Images[0].[ImageId,State]' --output text
  if [ -z "$id" ]; then P_RESULT=CREATE; P_MSG="copy of $SRC_AMI ($SRC_NAME) as $COPY_NAME (tagged Project=$PREFIX)"; return; fi
  read -r id st <<< "$id"
  q pj aws ec2 describe-images --image-ids "$id" --query "Images[0].Tags[?Key=='Project'].Value | [0]" --output text
  [ "$pj" = "$PREFIX" ] || die "AMI $id named $COPY_NAME is not tagged Project=$PREFIX (not ours)"
  case "$st" in
    available) P_RESULT=FIX; P_MSG="$id ($COPY_NAME) available; record COPY_AMI_ID" ;;
    pending) P_RESULT=RESUME; P_MSG="$id ($COPY_NAME) is being copied: wait" ;;
    *) die "AMI $id is in state $st" ;;
  esac
}
do_copy_ami() {
  local id="" st="" i
  copy_name
  q id aws ec2 describe-images --owners self --filters "Name=name,Values=$COPY_NAME" --query 'Images[0].ImageId' --output text
  if [ -z "$id" ]; then
    id=$(aws ec2 copy-image --source-image-id "$SRC_AMI" --source-region "$REGION" --name "$COPY_NAME" \
          --tag-specifications "ResourceType=image,Tags=[{Key=Project,Value=$PREFIX}]" "ResourceType=snapshot,Tags=[{Key=Project,Value=$PREFIX}]" \
          --query ImageId --output text)
    log "copy-image started: $id"
  fi
  for i in $(seq 1 120); do
    q st aws ec2 describe-images --image-ids "$id" --query 'Images[0].State' --output text
    case "$st" in available) break ;; failed|invalid|error|deregistered) die "$id state $st" ;; esac
    log "$id state ${st:-?}, waiting ($i/120)"; sleep 30
  done
  [ "$st" = available ] || die "$id not available after 60 min; run lp/10-deploy.sh again to keep waiting"
  state_set COPY_AMI_ID "$id"
}

# ====================================================================================================== builder
builder_policy_ok() {   # role has the boundary and the current inline policy (Sid EcrPushDemoRepo incl. read access); dies on a wrong boundary
  local b="" pol="" arn=""
  q arn aws iam get-role --role-name "$BROLE" --query Role.Arn --output text     # q: only NoSuchEntity means "absent"; AccessDenied etc. die
  [ -n "$arn" ] || return 1
  q b aws iam get-role --role-name "$BROLE" --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text
  [ "$b" = "$BOUNDARY_ARN" ] || die "role $BROLE exists without permissions boundary $BOUNDARY_ARN (found '${b:-none}'); run lp/90-cleanup.sh for it or delete it, then re-run"
  q pol aws iam get-role-policy --role-name "$BROLE" --policy-name "$PREFIX-p2-builder" --query PolicyDocument --output json
  [ -n "$pol" ] || return 1
  # current = Sid EcrPushDemoRepo exists AND it can read the vendor artifact back (BatchGetImage, GetDownloadUrlForLayer)
  # AND (v0.9) no statement of the inline policy has Resource "*" without a condition (Describe / EcrAuthToken region-bound)
  jq -e 'any(.Statement[]; .Sid == "EcrPushDemoRepo" and ((.Action | index("ecr:BatchGetImage")) != null) and ((.Action | index("ecr:GetDownloadUrlForLayer")) != null))
         and all(.Statement[]; .Resource != "*" or .Condition != null)' <<< "$pol" >/dev/null
}
probe_builder() {
  local s="" p=""
  if prod_ready && demo_ready; then P_RESULT=SKIP; P_MSG="not needed: prod AMI $P2_PROD_AMI and demo images already exist"; return; fi
  if [ -z "${COPY_AMI_ID:-}" ]; then P_RESULT=CREATE; P_MSG="create role $BROLE (boundary), SG, instance $PREFIX-p2-builder in $BUILDER_SUBNET (needs COPY_AMI_ID from copy-ami)"; return; fi
  s=$(builder_state)
  if [ -z "$s" ]; then
    q s aws ec2 describe-instances --filters "Name=tag:Name,Values=$PREFIX-p2-builder" "Name=tag:Project,Values=$PREFIX" Name=instance-state-name,Values=pending,running,stopping,stopped \
        --query 'Reservations[0].Instances[0].[InstanceId,State.Name]' --output text
    if [ -n "$s" ]; then read -r BID s <<< "$s"; sset P2_BUILDER_ID "$BID"; P2_BUILDER_ID="$BID"; else s=""; fi
  fi
  if [ -z "$s" ]; then P_RESULT=CREATE; P_MSG="create role $BROLE (boundary $PREFIX-boundary), SG, build host ($BUILDER_TYPE) in $BUILDER_SUBNET"; return; fi
  if builder_policy_ok && [ "$s" = running ]; then
    q p aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$P2_BUILDER_ID" --query 'InstanceInformationList[0].PingStatus' --output text
    if [ "$p" = Online ]; then P_RESULT=SKIP; P_MSG="build host $P2_BUILDER_ID running, SSM Online, role policy current"; return; fi
  fi
  P_RESULT=FIX; P_MSG="build host $P2_BUILDER_ID is $s / role policy not current: (re)apply role policy, start, wait SSM Online"
}
do_builder() { bash "$ROOT/phase2/build/10-builder.sh"; reload_state; }

# ====================================================================================================== demo-images
DEMO_MISSING=""
probe_demo_images() {
  local v d dg mt need=0 rec
  DEMO_MISSING=""
  for v in wallet web unsigned; do
    d=$(demo_digest "$v")
    if [ -z "$d" ]; then DEMO_MISSING="$DEMO_MISSING $v"; continue; fi
    dg=${d%%	*}; mt=${d##*	}
    mt_ok "$mt" || die "$DEMO_REPO_NAME:$v is not a single image manifest (mediaType $mt)"
    rec=$(echo "$v" | tr '[:lower:]' '[:upper:]')
    eval "rec=\${DEMO_$rec:-}"
    [ "$rec" = "$REG/$DEMO_REPO_NAME@$dg" ] || need=1
  done
  if [ -z "$DEMO_MISSING" ]; then
    if [ "$need" = 0 ]; then P_RESULT=SKIP; P_MSG="wallet, web, unsigned present in $DEMO_REPO_NAME and recorded"; else P_RESULT=FIX; P_MSG="all three images exist; record their digests in state"; fi
    return
  fi
  if [ "$DRY" = 1 ] || ! builder_running; then
    P_RESULT=CREATE; P_MSG="build + push${DEMO_MISSING} on the build host (remote state not queried in --dry-run / builder not running)"; return
  fi
  remote_status /root/lp/demo.done /root/lp/demo-build.sh /root/lp/demo.log
  if [ "$R_DONE" = none ] && [ "$R_ALIVE" = 1 ]; then P_RESULT=RESUME; P_MSG="demo image build already running on the build host: wait"
  else P_RESULT=CREATE; P_MSG="build + push${DEMO_MISSING} on the build host (previous attempt: ${R_DONE})"; fi
}
do_demo_images() {
  local v d f vars rec seen=""
  vars=$(echo $DEMO_MISSING)
  if [ -n "$vars" ]; then
    need_builder
    remote_status /root/lp/demo.done /root/lp/demo-build.sh /root/lp/demo.log
    if [ "$R_DONE" = none ] && [ "$R_ALIVE" = 1 ]; then
      log "demo image build already running on $P2_BUILDER_ID: waiting for it"
    else
      f=$(mktemp)
      {
        echo "set -eu; mkdir -p /root/lp/demo; rm -f /root/lp/demo.done"
        echo "echo $(b64 "$ROOT/demo/Dockerfile") | base64 -d > /root/lp/demo/Dockerfile"
        echo "echo $(b64 "$LPD/builder/demo-build.sh") | base64 -d > /root/lp/demo-build.sh"
        echo "PREFIX='$PREFIX' REGION='$REGION' ACCOUNT='$ACCOUNT' VARIANTS='$vars' nohup bash /root/lp/demo-build.sh > /root/lp/demo.log 2>&1 &"
        echo 'echo "started demo image build pid $!"'
      } > "$f"
      bsh "$f" 8 || { rm -f "$f"; die "could not start the demo image build: $(tail -n 5 <<< "$BOUT")"; }
      rm -f "$f"; log "demo image build started on $P2_BUILDER_ID ($vars)"
    fi
    poll_remote /root/lp/demo.done /root/lp/demo-build.sh /root/lp/demo.log 1800 "demo image build" || die "demo image build process vanished without a result: $R_LOG"
    [ "$R_DONE" = 0 ] || die "demo image build failed (rc=$R_DONE): $R_LOG (full log: /root/lp/demo.log on $P2_BUILDER_ID)"
  fi
  for v in wallet web unsigned; do
    d=$(demo_digest "$v"); [ -n "$d" ] || die "$DEMO_REPO_NAME:$v not in ECR after the build"
    mt_ok "${d##*	}" || die "$DEMO_REPO_NAME:$v is not a single image manifest (${d##*	})"
    case " $seen " in *" ${d%%	*} "*) die "demo image $v has the same digest as another variant" ;; esac
    seen="$seen ${d%%	*}"
    rec=$(echo "$v" | tr '[:lower:]' '[:upper:]'); state_set "DEMO_$rec" "$REG/$DEMO_REPO_NAME@${d%%	*}"
  done
  reload_state
}

# ====================================================================================================== sign
TO_SIGN=""
verify_app() {   # verify_app <ref>: prints the app annotation of a valid signature ("" if none/invalid)
  "$COSIGN" verify --key "$ROOT/broker/cosign.pub" --insecure-ignore-tlog=true "$1" 2>/dev/null | jq -r '.[0].optional.app // empty' 2>/dev/null || true
}
probe_sign() {
  local pair ref app got
  TO_SIGN=""
  if [ -z "${DEMO_WALLET:-}" ] || [ -z "${DEMO_WEB:-}" ] || [ -z "${SIGN_KEY_ARN:-}" ] || [ ! -s "$ROOT/broker/cosign.pub" ]; then
    P_RESULT=CREATE; P_MSG="sign wallet (app=wallet) and web (app=web) with the KMS key (needs sign-key + demo-images)"; return
  fi
  ecr_auth
  for pair in "DEMO_WALLET:wallet" "DEMO_WEB:web"; do
    eval "ref=\${${pair%%:*}}"; app=${pair##*:}
    got=$(verify_app "$ref")
    if [ -z "$got" ]; then TO_SIGN="$TO_SIGN $pair"
    elif [ "$got" != "$app" ]; then die "$ref carries a valid signature for app='$got', expected '$app' (images are immutable; investigate)"; fi
  done
  if [ -z "$TO_SIGN" ]; then P_RESULT=SKIP; P_MSG="wallet and web carry valid signatures (app=wallet / app=web)"
  else P_RESULT=CREATE; P_MSG="sign:${TO_SIGN//DEMO_/ }"; fi
}
do_sign() {
  local pair ref
  for pair in $TO_SIGN; do
    eval "ref=\${${pair%%:*}}"
    bash "$ROOT/ci/sign.sh" "$ref" "${pair##*:}"
  done
  ecr_auth
  for pair in "DEMO_WALLET:wallet" "DEMO_WEB:web"; do
    eval "ref=\${${pair%%:*}}"
    [ "$(verify_app "$ref")" = "${pair##*:}" ] || die "verification of the new signature for $ref failed"
  done
}

# ====================================================================================================== source-volume
probe_source_volume() {
  local o=""
  if prod_ready; then P_RESULT=SKIP; P_MSG="not needed: prod AMI $P2_PROD_AMI exists"; return; fi
  if [ -z "${P2_BUILDER_ID:-}" ] || [ -z "${COPY_AMI_ID:-}" ] || ! builder_running; then
    P_RESULT=CREATE; P_MSG="create EBS volume from the root snapshot of the copied EKS AMI and attach it to the build host (needs builder)"; return; fi
  o=$(bash "$ROOT/phase2/build/35-source-volume.sh" --check 2>/dev/null | tail -1 || true)
  case "$o" in
    "CHECK OK"*) P_RESULT=SKIP; P_MSG="$o" ;;
    *) P_RESULT=CREATE; P_MSG="${o#CHECK: }" ;;
  esac
}
do_source_volume() { need_builder; bash "$ROOT/phase2/build/35-source-volume.sh"; reload_state; }

# ====================================================================================================== build
collect_build() {
  local raw p4 p7 p12 f
  f=$(mktemp); { echo "VAR='$BUILD_VAR'"; cat "$LPD/builder/collect-build.sh"; } > "$f"
  bsh "$f" 8 || { rm -f "$f"; die "cannot read the build result from the build host: $(tail -n 5 <<< "$BOUT")"; }
  rm -f "$f"
  raw=$(sed -n 's/^LP_RAW=//p' <<< "$BOUT" | tail -1)
  p4=$(sed -n 's/^LP_PCR4=//p' <<< "$BOUT" | tail -1 | lower); p7=$(sed -n 's/^LP_PCR7=//p' <<< "$BOUT" | tail -1 | lower)
  p12=$(sed -n 's/^LP_PCR12=//p' <<< "$BOUT" | tail -1 | lower)
  [[ "$raw" == /root/p2/*.raw ]] || die "no raw image found under /root/p2/eks-$BUILD_VAR on the build host"
  [[ "$p4" =~ $HEX96 ]] && [[ "$p7" =~ $HEX96 ]] && [[ "$p12" =~ $HEX96 ]] || die "pcr_measurements.json has no valid PCR4/7/12 (got '$p4' '$p7' '$p12')"
  state_set P2_PROD_RAW "$raw"; state_set P2_PROD_PCR4 "$p4"; state_set P2_PROD_PCR7 "$p7"; state_set P2_PROD_PCR12 "$p12"
  state_set P2_PROD_PCR13 "$ZERO96"; state_set LP_BUILD_PROFILE "$BUILD_PROFILE"
  state_set LP_BUILD_FP "$(sha256_fp)"
  reload_state
  log "build result: raw $raw, PCR4 ${p4:0:16}..., PCR12 all-zero=$([ "$p12" = "$ZERO96" ] && echo yes || echo NO)"
}
sha256_fp() { (cat "$ROOT/broker/cosign.pub"; BUILD_ID_ONLY=1 bash "$ROOT/phase2/build/40-build-eks.sh" 2>/dev/null) | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16; }
ensure_vendor() {
  mkdir -p "$ROOT/broker/vendor"
  [ -s "$ROOT/broker/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz.sha256" ] \
    || cp "$LPD/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz.sha256" "$ROOT/broker/vendor/" 2>/dev/null \
    || die "no lp/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz.sha256 for CRICTL_VERSION=$CRICTL_VERSION"
}
probe_build() {
  if prod_ready; then P_RESULT=SKIP; P_MSG="not needed: prod AMI $P2_PROD_AMI exists"; return; fi
  if [ -n "${P2_PROD_RAW:-}" ] && [ -n "${P2_PROD_PCR4:-}" ] && [ "${LP_BUILD_PROFILE:-prod}" = "$BUILD_PROFILE" ]; then
    P_RESULT=SKIP; P_MSG="image built: $P2_PROD_RAW (PCR4 ${P2_PROD_PCR4:0:16}...)"
    [ "${LP_BUILD_FP:-}" = "$(sha256_fp)" ] || log "WARNING: the build inputs (cosign.pub / sources) changed since the image was built; the image is NOT rebuilt"
    return
  fi
  if [ "$DRY" = 1 ] || [ -z "${P2_BUILDER_ID:-}" ] || ! builder_running; then
    P_RESULT=CREATE; P_MSG="KIWI build of the prod image on the build host (remote state not queried in --dry-run / builder not running)"; return; fi
  remote_status /root/p2/eks-$BUILD_VAR.done /root/p2/build-eks.sh /root/p2/eks-$BUILD_VAR.log
  if [ "$R_DONE" = 0 ]; then P_RESULT=FIX; P_MSG="build finished on the build host; collect raw path and PCR reference values"
  elif [ "$R_DONE" = none ] && [ "$R_ALIVE" = 1 ]; then P_RESULT=RESUME; P_MSG="KIWI build already running on the build host: wait"
  else P_RESULT=CREATE; P_MSG="KIWI build of the prod image (previous attempt: ${R_DONE})"; fi
}
do_build() {
  need_builder
  remote_status /root/p2/eks-$BUILD_VAR.done /root/p2/build-eks.sh /root/p2/eks-$BUILD_VAR.log
  if [ "$R_DONE" != 0 ] && ! { [ "$R_DONE" = none ] && [ "$R_ALIVE" = 1 ]; }; then
    ensure_vendor
    [ -s "$ROOT/broker/cosign.pub" ] || die "broker/cosign.pub missing (step sign-key)"
    bsh_cmd "rm -f /root/p2/eks-$BUILD_VAR.done /root/p2/upload-$UP_PFX.log; mkdir -p /root/p2" 4 || true
    bash "$ROOT/phase2/build/40-build-eks.sh" "$BUILD_PROFILE" "$BUILD_VAR"
  fi
  poll_remote /root/p2/eks-$BUILD_VAR.done /root/p2/build-eks.sh /root/p2/eks-$BUILD_VAR.log 2700 "KIWI build" || die "build process vanished without a result: $R_LOG"
  [ "$R_DONE" = 0 ] || die "KIWI build failed (rc=$R_DONE): $R_LOG (log: /root/p2/eks-$BUILD_VAR.log on $P2_BUILDER_ID)"
  collect_build
}

# ====================================================================================================== upload
U_AMI=""; U_SNAP=""; U_ALIVE=0; U_LOG=""
upload_status() {
  local rc=0
  bsh_cmd "L=/root/p2/upload-$UP_PFX.log
grep -E '^(SNAP|AMI)=' \$L 2>/dev/null | tail -2 | sed 's/^/LP_RES /'
if pgrep -f upload-raw.sh >/dev/null 2>&1; then echo LP_ALIVE=1; else echo LP_ALIVE=0; fi
tail -n 3 \$L 2>/dev/null | sed 's/^/LP_LOG /'" 8 || rc=$?
  U_AMI=$(sed -n 's/^LP_RES AMI=//p' <<< "$BOUT" | tail -1); U_SNAP=$(sed -n 's/^LP_RES SNAP=//p' <<< "$BOUT" | tail -1)
  U_ALIVE=$(sed -n 's/^LP_ALIVE=//p' <<< "$BOUT" | tail -1); U_LOG=$(sed -n 's/^LP_LOG //p' <<< "$BOUT")
  [ -n "$U_ALIVE" ] || die "cannot query the build host (ssm-run rc=$rc): $(tail -n 5 <<< "$BOUT")"
}
probe_upload() {
  if prod_ready; then P_RESULT=SKIP; P_MSG="prod AMI $P2_PROD_AMI available"; return; fi
  if [ -z "${P2_PROD_RAW:-}" ]; then P_RESULT=CREATE; P_MSG="dd the raw image to an EBS volume, snapshot, register AMI (needs build)"; return; fi
  if [ "$DRY" = 1 ] || [ -z "${P2_BUILDER_ID:-}" ] || ! builder_running; then
    P_RESULT=CREATE; P_MSG="upload $P2_PROD_RAW as AMI $UP_PFX-<time> (remote state not queried in --dry-run / builder not running)"; return; fi
  upload_status
  if [[ "$U_AMI" == ami-* ]]; then P_RESULT=FIX; P_MSG="upload finished on the build host ($U_AMI); register it in state"
  elif [ "$U_ALIVE" = 1 ]; then P_RESULT=RESUME; P_MSG="upload already running on the build host: wait"
  else P_RESULT=CREATE; P_MSG="upload $P2_PROD_RAW as AMI $UP_PFX-<time>"; fi
}
do_upload() {
  local t0=$SECONDS st="" tags="" i
  need_builder
  upload_status
  if [[ "$U_AMI" != ami-* ]] && [ "$U_ALIVE" = 0 ]; then bash "$ROOT/phase2/build/30-upload-example.sh" "$P2_PROD_RAW" "$UP_PFX"; fi
  while :; do
    upload_status
    [[ "$U_AMI" == ami-* ]] && [[ "$U_SNAP" == snap-* ]] && break
    [ "$U_ALIVE" = 1 ] || die "upload failed (no AMI in the log): $U_LOG (log: /root/p2/upload-$UP_PFX.log on $P2_BUILDER_ID)"
    [ $((SECONDS - t0)) -lt 2400 ] || die "upload still running after 40 min; run lp/10-deploy.sh again to keep waiting"
    log "upload: running ($(( (SECONDS - t0) / 60 )) min); $(tail -n 1 <<< "$U_LOG" | cut -c1-160)"; sleep 30
  done
  for i in $(seq 1 40); do
    q st aws ec2 describe-images --image-ids "$U_AMI" --query 'Images[0].State' --output text
    [ "$st" = available ] && break; sleep 15
  done
  [ "$st" = available ] || die "AMI $U_AMI is '$st', not available"
  q tags aws ec2 describe-images --image-ids "$U_AMI" --query "Images[0].[TpmSupport,BootMode,Tags[?Key=='Project'].Value | [0]]" --output text
  [ "$tags" = "v2.0	uefi	$PREFIX" ] || die "AMI $U_AMI: expected TpmSupport v2.0 / BootMode uefi / tag Project=$PREFIX, got '$tags'"
  state_set P2_PROD_AMI "$U_AMI"; state_set P2_PROD_SNAP "$U_SNAP"; state_set LP_AMI_PROFILE "$BUILD_PROFILE"; reload_state
  log "prod AMI $U_AMI (snapshot $U_SNAP)"
}

# ====================================================================================================== node-role
node_role_ok() {   # node_role_ok <need kms statement 0|1>: 0 = role complete; 1 = incomplete/absent; dies on a wrong boundary
  local arn="" b="" att="" pol="" p aes=""
  q arn aws iam get-role --role-name "$NROLE" --query Role.Arn --output text
  [ -n "$arn" ] || return 1
  q b aws iam get-role --role-name "$NROLE" --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text
  [ "$b" = "$BOUNDARY_ARN" ] || die "role $NROLE exists without permissions boundary $BOUNDARY_ARN (found '${b:-none}'); delete it (lp/90-cleanup.sh) and re-run"
  q att aws iam list-attached-role-policies --role-name "$NROLE" --query 'AttachedPolicies[].PolicyName' --output text
  for p in AmazonEKSWorkerNodePolicy AmazonEKS_CNI_Policy AmazonEC2ContainerRegistryReadOnly; do grep -qw "$p" <<< "$att" || return 1; done
  if [ "$ENABLE_SSM" = true ]; then grep -qw AmazonSSMManagedInstanceCore <<< "$att" || return 1; fi
  q pol aws iam get-role-policy --role-name "$NROLE" --policy-name "$PREFIX-p2-node" --query PolicyDocument --output json
  [ -n "$pol" ] || return 1
  if [ "$1" = 1 ]; then jq -e --arg k "${P2_RELEASE_KEY_ARN:-x}" 'any(.Statement[]; .Sid == "DecryptP2ReleaseKeyOnly" and .Resource == $k)' <<< "$pol" >/dev/null || return 1; fi
  q aes aws eks list-access-entries --cluster-name "$CLUSTER" --query accessEntries --output text
  tr '\t' '\n' <<< "$aes" | grep -qx "$arn" || return 1
  [ "${P2_NODE_ROLE_ARN:-}" = "$arn" ] || return 1
}
role_exists() {   # role_exists <name>: 0 if it exists, 1 if NoSuchEntity; any other error (AccessDenied ...) dies, never "absent"
  local a=""
  q a aws iam get-role --role-name "$1" --query Role.Arn --output text
  [ -n "$a" ]
}
probe_node_role() {
  if node_role_ok 0; then P_RESULT=SKIP; P_MSG="role $NROLE (boundary, 3 managed policies, inline policy, EC2_LINUX access entry)"
  elif role_exists "$NROLE"; then P_RESULT=FIX; P_MSG="role $NROLE exists but is incomplete / not recorded: complete it"
  else P_RESULT=CREATE; P_MSG="create role $NROLE with boundary $PREFIX-boundary, 3 managed policies, inline policy, EC2_LINUX access entry"; fi
}
do_node_role() { bash "$ROOT/phase2/build/60-node-role.sh"; reload_state; }
probe_node_role_kms() {
  if [ -z "${P2_RELEASE_KEY_ARN:-}" ]; then P_RESULT=CREATE; P_MSG="add kms:Decrypt on the release key to $NROLE (after release-key)"; return; fi
  if node_role_ok 1; then P_RESULT=SKIP; P_MSG="$NROLE may kms:Decrypt on $P2_RELEASE_KEY_ARN"
  elif ! role_exists "$NROLE"; then P_RESULT=CREATE; P_MSG="role $NROLE absent (step node-role first)"
  else P_RESULT=FIX; P_MSG="add kms:Decrypt on the release key to the inline policy of $NROLE"; fi
}
do_node_role_kms() { bash "$ROOT/phase2/build/60-node-role.sh"; reload_state; }

# ====================================================================================================== nodegroup
node_ready_count() {   # prints the number of Ready nodes of the node group
  local r=""
  kq r get nodes -l "eks.amazonaws.com/nodegroup=$NG" -o 'jsonpath={range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}'
  grep -c '^True$' <<< "$r" || true
}
ng_labels_missing() {   # sets LBL_MISSING: "k=v ..." of the wanted labels (lp's own + NODEGROUP_LABELS) the node group does not have
  local cur="" kv
  LBL_MISSING=""
  q cur aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query 'nodegroup.labels' --output json
  for kv in nitrotpm=true eksntpm-phase=2 eksntpm-variant=prod $NODEGROUP_LABELS; do
    jq -e --arg k "${kv%%=*}" --arg v "${kv#*=}" '(. // {})[$k] == $v' <<< "${cur:-null}" >/dev/null || LBL_MISSING="$LBL_MISSING $kv"
  done
  LBL_MISSING="${LBL_MISSING# }"
}
probe_nodegroup() {
  local info="" st lt ver lami="" tg=""
  if profile_pending; then P_RESULT=FIX; P_MSG="ENABLE_SSM=$ENABLE_SSM: roll node group $NG to the new $UP_PFX AMI (after upload)"; return; fi
  if [ -z "${P2_PROD_AMI:-}" ] || [ -z "${P2_NODE_ROLE_ARN:-}" ]; then
    P_RESULT=CREATE; P_MSG="launch template $PREFIX-p2-prod-lt + managed node group $NG (needs prod AMI + node role)"; return; fi
  q info aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query 'nodegroup.[status,launchTemplate.id,launchTemplate.version]' --output text
  if [ -z "$info" ]; then P_RESULT=CREATE; P_MSG="create launch template $PREFIX-p2-prod-lt (AMI $P2_PROD_AMI, IMDSv2, hop 1, encrypted data disk) + node group $NG (taint nitrotpm=true:NoSchedule), wait ACTIVE + node Ready"; return; fi
  read -r st lt ver <<< "$info"
  q tg aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query 'nodegroup.tags.Project' --output text
  [ "$tg" = "$PREFIX" ] || die "node group $NG is not tagged Project=$PREFIX (not ours)"
  case "$st" in
    CREATING|UPDATING) P_RESULT=RESUME; P_MSG="node group $NG is $st: wait"; return ;;
    CREATE_FAILED) P_RESULT=FIX; P_MSG="node group $NG is CREATE_FAILED (ours, tagged Project=$PREFIX): delete it, wait until gone, create it again"; return ;;
    ACTIVE) ;;
    *) die "node group $NG is $st; see: aws eks describe-nodegroup --cluster-name $CLUSTER --nodegroup-name $NG --query nodegroup.health.issues" ;;
  esac
  q lami aws ec2 describe-launch-template-versions --launch-template-id "$lt" --versions "$ver" --query 'LaunchTemplateVersions[0].LaunchTemplateData.ImageId' --output text
  if [ "$lami" != "$P2_PROD_AMI" ]; then P_RESULT=FIX; P_MSG="node group $NG runs AMI $lami (launch template v$ver); roll it to $P2_PROD_AMI"; return; fi
  ng_labels_missing
  if [ -n "$LBL_MISSING" ]; then P_RESULT=FIX; P_MSG="node group $NG lacks the labels $LBL_MISSING (lp.env NODEGROUP_LABELS): add them (update-nodegroup-config; nodes are not replaced)"; return; fi
  if [ "$(node_ready_count)" -ge 1 ]; then P_RESULT=SKIP; P_MSG="node group $NG ACTIVE on $P2_PROD_AMI, $(node_ready_count) node(s) Ready${KUBE_ERR:+ (kubectl: $KUBE_ERR)}"
  else P_RESULT=RESUME; P_MSG="node group $NG ACTIVE but no node Ready yet${KUBE_ERR:+ (kubectl: $KUBE_ERR)}: wait"; fi
}
# wait_ng_update <update-id>: wait until the node group update is Successful (Failed / Cancelled stop the deploy)
wait_ng_update() {
  local id="$1" st="" i
  for i in $(seq 1 120); do
    q st aws eks describe-update --name "$CLUSTER" --nodegroup-name "$NG" --update-id "$id" --query update.status --output text
    case "$st" in
      Successful) log "node group update $id: Successful"; return 0 ;;
      Failed|Cancelled) die "node group update $id is $st: $(aws eks describe-update --name "$CLUSTER" --nodegroup-name "$NG" --update-id "$id" --query 'update.errors[].errorMessage' --output text | cut -c1-300)" ;;
    esac
    log "node group update $id: ${st:-?} ($i/120)"; sleep 30
  done
  die "node group update $id still ${st:-?} after 60 min; run lp/10-deploy.sh again to keep waiting"
}
wait_ng_updates_running() {   # RESUME case (update id unknown): wait for every update that is still InProgress
  local ids="" id st=""
  q ids aws eks list-updates --name "$CLUSTER" --nodegroup-name "$NG" --query updateIds --output text
  for id in $ids; do
    q st aws eks describe-update --name "$CLUSTER" --nodegroup-name "$NG" --update-id "$id" --query update.status --output text
    [ "$st" != InProgress ] || wait_ng_update "$id"
  done
}
do_nodegroup() {
  local i st="" n out uid=""
  q st aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query nodegroup.status --output text
  if [ "$st" = CREATE_FAILED ]; then   # probe_nodegroup verified the Project tag; a failed create cannot be repaired, only recreated
    log "FIX: node group $NG is CREATE_FAILED ($(aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query 'nodegroup.health.issues[].code' --output text)); deleting it to create it again"
    aws eks delete-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query nodegroup.status --output text >/dev/null
    for i in $(seq 1 60); do
      q st aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query nodegroup.status --output text
      [ -n "$st" ] || break
      log "waiting for node group $NG to be deleted: $st ($i/60)"; sleep 20
    done
    [ -z "$st" ] || die "node group $NG still $st after 20 min; run lp/10-deploy.sh again"
    log "node group $NG deleted"
  fi
  if [ "$P_RESULT" != RESUME ]; then
    out=$(bash "$ROOT/phase2/build/55-nodegroup-prod.sh" "$P2_PROD_AMI") || die "phase2/build/55-nodegroup-prod.sh failed"
    reload_state
    uid=$(grep -E '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' <<< "$out" | tail -1 || true)   # update id (printed only when an existing group is rolled)
    sleep 20
  fi
  if [ -n "$uid" ]; then wait_ng_update "$uid"; else wait_ng_updates_running; fi
  for i in $(seq 1 80); do
    q st aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query nodegroup.status --output text
    case "$st" in
      ACTIVE) break ;;
      CREATE_FAILED|DEGRADED|DELETING|DELETE_FAILED) die "node group $NG is $st: $(aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query 'nodegroup.health.issues' --output json | tr -d '\n ' | cut -c1-400)" ;;
    esac
    log "node group $NG: $st ($i/80)"; sleep 30
  done
  [ "$st" = ACTIVE ] || die "node group $NG not ACTIVE after 40 min; run lp/10-deploy.sh again"
  for i in $(seq 1 60); do
    n=$(node_ready_count); [ "$n" -ge 1 ] && break
    log "waiting for a Ready node of $NG ($i/60)"; sleep 15
  done
  [ "${n:-0}" -ge 1 ] || die "no Ready node in $NG after 15 min (console: lp/10-deploy.sh --only verify-pcr shows the boot evidence)"
  for i in $(seq 1 40); do   # the Ready node must be the one launched from the prod AMI (not an old node of a roll)
    [ -n "$(node_instance)" ] && break
    log "waiting for a running node of $NG launched from $P2_PROD_AMI ($i/40)"; sleep 15
  done
  [ -n "$(node_instance)" ] || die "no running node of $NG launched from the prod AMI $P2_PROD_AMI"
}

# ====================================================================================================== verify-pcr
node_instance() {   # a running node of the node group that was launched from the prod AMI P2_PROD_AMI (not an old node during a roll)
  local i=""
  [ -n "${P2_PROD_AMI:-}" ] || { echo ""; return 0; }
  q i aws ec2 describe-instances --filters "Name=tag:eks:nodegroup-name,Values=$NG" "Name=tag:eks:cluster-name,Values=$CLUSTER" "Name=image-id,Values=$P2_PROD_AMI" Name=instance-state-name,Values=running --query 'Reservations[].Instances[].InstanceId' --output text
  echo "${i%%[[:space:]]*}"
}
probe_verify_pcr() {
  local iid
  if profile_pending; then P_RESULT=CREATE; P_MSG="ENABLE_SSM=$ENABLE_SSM: compare the PCRs of the new node with the new build-time reference (after nodegroup)"; return; fi
  if [ -z "${P2_PROD_PCR4:-}" ]; then P_RESULT=CREATE; P_MSG="compare the node's boot-time PCR4/7/12/13 (console evidence) with the build-time reference (needs build + nodegroup)"; return; fi
  iid=$(node_instance)
  if [ -z "$iid" ]; then P_RESULT=CREATE; P_MSG="compare the node's boot-time PCRs with the build-time reference (no running node of $NG launched from the prod AMI $P2_PROD_AMI yet)"; return; fi
  if [ "${LP_PCR_VERIFIED:-}" = "$iid" ]; then P_RESULT=SKIP; P_MSG="node $iid: live PCR4/7/12/13 == build-time reference (verified earlier)"
  else P_RESULT=CREATE; P_MSG="compare PCR4/7/12/13 of node $iid (console evidence EKSNTPM-EVIDENCE) with the build-time reference"; fi
}
do_verify_pcr() {
  local iid out blk i p4 p7 p12 p13 pubsha want_pub
  iid=$(node_instance); [ -n "$iid" ] || die "no running node of $NG launched from the prod AMI ${P2_PROD_AMI:-?}"
  for i in $(seq 1 60); do
    out=$(aws ec2 get-console-output --instance-id "$iid" --latest --query Output --output text 2>/dev/null | tr -d '\r' || true)
    # the console prefixes every line with "[ 55.35] eksntpm-evidence[3810]: " (journal format): keep only "EKSNTPM-EVIDENCE ..." onward
    blk=$(awk '/EKSNTPM-EVIDENCE begin /{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' <<< "$out" | sed 's/^.*EKSNTPM-EVIDENCE /EKSNTPM-EVIDENCE /')
    grep -q 'EKSNTPM-EVIDENCE end' <<< "$blk" && break
    log "waiting for the boot evidence on the console of $iid ($i/60)"; sleep 15
  done
  grep -q 'EKSNTPM-EVIDENCE end' <<< "$blk" || die "no EKSNTPM-EVIDENCE block on the console of $iid (the node booted without the evidence service?)"
  pcr() { sed -n "s/^EKSNTPM-EVIDENCE  *$1 *: 0x\([0-9A-Fa-f]*\).*/\1/p" <<< "$blk" | head -1 | lower; }
  p4=$(pcr 4); p7=$(pcr 7); p12=$(pcr 12); p13=$(pcr 13)
  log "live: PCR4 ${p4:0:16}... PCR7 ${p7:0:16}... PCR12 ${p12:0:8}... PCR13 ${p13:0:8}..."
  [ "$p4" = "$P2_PROD_PCR4" ] || die "PCR4 mismatch: live $p4, build-time reference $P2_PROD_PCR4 (do NOT create the release key; the node does not run the image that was built)"
  [ "$p7" = "$P2_PROD_PCR7" ] || die "PCR7 mismatch: live $p7, reference $P2_PROD_PCR7"
  [ "$p12" = "$P2_PROD_PCR12" ] || die "PCR12 mismatch: live $p12, reference $P2_PROD_PCR12"
  [ "$p13" = "$P2_PROD_PCR13" ] || die "PCR13 is not the all-zero value (live $p13)"
  pubsha=$(sed -n 's/^EKSNTPM-EVIDENCE cosign_pub_sha256=//p' <<< "$blk" | head -1)
  want_pub=$( (sha256sum "$ROOT/broker/cosign.pub" 2>/dev/null || shasum -a 256 "$ROOT/broker/cosign.pub") | cut -d' ' -f1)
  [ -n "$pubsha" ] || die "the boot evidence of $iid has no cosign_pub_sha256 line: cannot prove which verification key the image carries (fail closed; do NOT create the release key)"
  [ "$pubsha" = "$want_pub" ] || die "the image carries a different verification key (cosign_pub_sha256 $pubsha != $want_pub)"
  state_set LP_PCR_VERIFIED "$iid"
  log "node $iid: live PCR4/7/12/13 == build-time reference"
}

# ====================================================================================================== release-key
release_policy_ok() {   # release_policy_ok <policy json> <vpc>
  # KMS returns a single-valued condition as a plain string, a multi-valued one as an array: normalise before comparing
  jq -e --arg p4 "$P2_PROD_PCR4" --arg p12 "$P2_PROD_PCR12" --arg p13 "$P2_PROD_PCR13" --arg role "$P2_NODE_ROLE_ARN" --arg vpc "$2" '
    def L: [.] | flatten;
    (.Statement[] | select(.Sid == "AllowAttestedDecryptByP2Node")) as $a
    | ($a.Principal.AWS | L) == [$role]
    and ($a.Condition.StringEqualsIgnoreCase["kms:RecipientAttestation:NitroTPMPCR4"] | L) == [$p4]
    and ($a.Condition.StringEqualsIgnoreCase["kms:RecipientAttestation:NitroTPMPCR12"] | L) == [$p12]
    and ($a.Condition.StringEqualsIgnoreCase["kms:RecipientAttestation:NitroTPMPCR13"] | L) == [$p13]
    and ($a.Condition.StringEquals["aws:Ec2InstanceSourceVpc"] | L) == [$vpc]
    and ([.Statement[] | select(.Sid == "DenyDecryptOutsideVpc")] | length == 1)' <<< "$1" >/dev/null
}
probe_release_key() {
  local al="alias/$PREFIX-p2-release" kid="" tg="" arn="" pol="" vpc=""
  if profile_pending; then P_RESULT=FIX; P_MSG="ENABLE_SSM=$ENABLE_SSM: put-key-policy on $al with the PCR4 of the new image (after verify-pcr)"; return; fi
  if [ -z "${P2_PROD_PCR4:-}" ] || [ -z "${P2_NODE_ROLE_ARN:-}" ]; then P_RESULT=CREATE; P_MSG="KMS release key $al (PCR4+12+13, node role, VPC binding; needs build + node-role)"; return; fi
  q kid aws kms describe-key --key-id "$al" --query KeyMetadata.KeyId --output text
  if [ -z "$kid" ]; then P_RESULT=CREATE; P_MSG="create KMS release key $al (tag Project=$PREFIX) bound to PCR4 ${P2_PROD_PCR4:0:16}..., PCR12/13, role $NROLE, VPC"; return; fi
  qt tg aws kms list-resource-tags --key-id "$kid" --query "Tags[?TagKey=='Project'].TagValue | [0]" --output text
  [ "$tg" = "$PREFIX" ] || die "$al exists but its key is not tagged Project=$PREFIX (not ours; refusing to change its policy)"
  q arn aws kms describe-key --key-id "$kid" --query KeyMetadata.Arn --output text
  q vpc aws eks describe-cluster --name "$CLUSTER" --query cluster.resourcesVpcConfig.vpcId --output text
  q pol aws kms get-key-policy --key-id "$kid" --policy-name default --query Policy --output text
  if release_policy_ok "$pol" "$vpc" && [ "${P2_RELEASE_KEY_ARN:-}" = "$arn" ]; then P_RESULT=SKIP; P_MSG="$al ($arn): policy == PCR4 ${P2_PROD_PCR4:0:16}..., PCR12, PCR13, node role, VPC $vpc"
  else P_RESULT=FIX; P_MSG="$al exists but its policy / state record differs from the current build + node role: put-key-policy"; fi
}
do_release_key() {
  local vpc=""
  q vpc aws eks describe-cluster --name "$CLUSTER" --query cluster.resourcesVpcConfig.vpcId --output text
  [ -n "$vpc" ] || die "cannot read the VPC id of cluster $CLUSTER"
  VPC_BIND="$vpc" bash "$ROOT/phase2/build/70-release-key.sh"; reload_state
}

# ====================================================================================================== ns
probe_ns() {
  local own="" rc=0 q2=""
  own=$(kubectl get namespace kbdemo -o 'jsonpath={.metadata.labels.project}' 2>"$STATE/.q.err") || rc=$?
  if [ $rc -ne 0 ]; then
    if grep -q NotFound "$STATE/.q.err"; then P_RESULT=CREATE; P_MSG="create namespace kbdemo (label project=$PREFIX) + guardrails"; return; fi
    [ "$DRY" = 1 ] && { P_RESULT=CREATE; P_MSG="namespace kbdemo + guardrails (kubectl not usable: $(tr '\n' ' ' < "$STATE/.q.err" | cut -c1-120))"; return; }
    die "kubectl get namespace kbdemo: $(cat "$STATE/.q.err")"
  fi
  [ "$own" = "$PREFIX" ] || die "namespace kbdemo exists but is not labelled project=$PREFIX (not ours; lp never modifies it)"
  kq q2 -n kbdemo get resourcequota "$PREFIX-no-tpm-device" -o name
  if [ -n "$q2" ]; then P_RESULT=SKIP; P_MSG="namespace kbdemo (project=$PREFIX) with guardrails"
  else P_RESULT=FIX; P_MSG="namespace kbdemo exists (ours); apply the guardrails ResourceQuota"; fi
}
do_ns() { sed "s/eksntpm/$PREFIX/g" "$ROOT/k8s/guardrails.yaml" | kubectl apply -f - >&2; }

# ====================================================================================================== seal
SEAL_TODO=""
probe_seal() {
  local pair name app sid tg="" rec exists key
  SEAL_TODO=""
  if [ -z "${P2_RELEASE_KEY_ARN:-}" ]; then P_RESULT=CREATE; P_MSG="seal secrets p2-wallet (app=wallet) and p2-web (app=web) under the release key (after release-key)"; return; fi
  for pair in $SECRETS; do
    name=${pair%%:*}; app=${pair##*:}; sid="$PREFIX/$name"
    q tg aws secretsmanager describe-secret --secret-id "$sid" --query "Tags[?Key=='Project'].Value | [0]" --output text
    exists=0; q _ds aws secretsmanager describe-secret --secret-id "$sid" --query ARN --output text   # q: NotFound -> "", any other error (AccessDenied ...) -> die
    [ -z "$_ds" ] || exists=1
    if [ "$exists" = 1 ] && [ "$tg" != "$PREFIX" ]; then die "secret $sid exists but is not tagged Project=$PREFIX (not ours)"; fi
    key=$(echo "LP_SEALED_$name" | tr '-' '_'); eval "rec=\${$key:-}"
    if [ "$exists" = 1 ] && [ "$rec" = "$P2_RELEASE_KEY_ARN" ] && [ -s "$STATE/$name.txt" ]; then continue; fi
    SEAL_TODO="$SEAL_TODO $pair"
  done
  if [ -z "$SEAL_TODO" ]; then P_RESULT=SKIP; P_MSG="secrets $PREFIX/p2-wallet and $PREFIX/p2-web sealed under the current release key"
  else P_RESULT=CREATE; P_MSG="seal:$SEAL_TODO (random 256-bit value, KMS Encrypt with app context, ciphertext only in Secrets Manager)"; fi
}
do_seal() {
  local pair name app key
  for pair in $SEAL_TODO; do
    name=${pair%%:*}; app=${pair##*:}
    if [ ! -s "$STATE/$name.txt" ]; then ( umask 077; printf '%s' "$(openssl rand -hex 32)" > "$STATE/$name.txt" ); fi
    SEAL_KEY_ARN="$P2_RELEASE_KEY_ARN" bash "$ROOT/ci/seal-secret.sh" "$name" "$app" "$STATE/$name.txt"
    key=$(echo "LP_SEALED_$name" | tr '-' '_'); state_set "$key" "$P2_RELEASE_KEY_ARN"
  done
  reload_state
}

# ====================================================================================================== smoke
smoke_fp() { echo "${P2_PROD_AMI:-}|${P2_RELEASE_KEY_ARN:-}|${DEMO_WALLET:-}|${DEMO_WEB:-}|${DEMO_UNSIGNED:-}"; }
probe_smoke() {
  if profile_pending; then P_RESULT=CREATE; P_MSG="ENABLE_SSM=$ENABLE_SSM: smoke test on the new node (after release-key)"; return; fi
  if [ -z "${P2_RELEASE_KEY_ARN:-}" ] || [ -z "${DEMO_UNSIGNED:-}" ]; then P_RESULT=CREATE; P_MSG="smoke test on the prod node (needs everything before)"; return; fi
  if [ "$FORCE" = 0 ] && [ "${LP_SMOKE_OK:-}" = "$(smoke_fp)" ]; then P_RESULT=SKIP; P_MSG="smoke test passed earlier for this AMI / key / images (--only smoke --force repeats it)"
  else P_RESULT=CREATE; P_MSG="3 client pods on $NG: signed wallet -> 200 + sha256 of p2-wallet; unsigned -> 403 unsigned; web -> wallet 403 kms-denied"; fi
}
ask() {   # ask <pod> <secret name> -> "<code> sha256=<hex> bytes=<n>" or "<code> <json>"  (plaintext is never printed)
  kubectl -n kbdemo exec "$1" -- sh -c 'c=$(curl -s -o /tmp/kb.out -w "%{http_code}" --unix-socket /kb/broker.sock http://x/v1/secrets/'"$2"')
    if [ "$c" = 200 ]; then echo "$c sha256=$(sha256sum < /tmp/kb.out | cut -d" " -f1) bytes=$(wc -c < /tmp/kb.out)"
    else echo "$c $(cat /tmp/kb.out)"; fi; rm -f /tmp/kb.out' 2>&1
}
do_smoke() {
  local pair pod img wsha r1 r2 r3 ng bad=0 field
  ng="$NG"
  wsha=$( (sha256sum "$STATE/p2-wallet.txt" 2>/dev/null || shasum -a 256 "$STATE/p2-wallet.txt") | cut -d' ' -f1)
  [ -n "$wsha" ] || die "no plaintext reference $STATE/p2-wallet.txt (run step seal)"
  for pair in "lp-smoke-wallet:$DEMO_WALLET" "lp-smoke-unsigned:$DEMO_UNSIGNED" "lp-smoke-web:$DEMO_WEB"; do
    pod=${pair%%:*}; img=${pair#*:}
    kubectl -n kbdemo delete pod "$pod" --ignore-not-found --wait=true >/dev/null 2>&1 || true
    NODEGROUP="$ng" PREFIX="$PREFIX" "$ROOT/k8s/client-pod.sh" "$pod" "$img" | kubectl apply -f - >/dev/null
  done
  for pair in lp-smoke-wallet lp-smoke-unsigned lp-smoke-web; do
    kubectl -n kbdemo wait --for=condition=Ready "pod/$pair" --timeout=300s >/dev/null || die "pod $pair not Ready in 5 min (kubectl -n kbdemo describe pod $pair)"
  done
  r1=$(ask lp-smoke-wallet wallet); log "signed wallet image asks wallet   -> ${r1:0:120}"
  r2=$(ask lp-smoke-unsigned wallet); log "unsigned image asks wallet        -> ${r2:0:160}"
  r3=$(ask lp-smoke-web wallet); log "web image asks wallet             -> ${r3:0:160}"
  [[ "$r1" == "200 sha256=$wsha "* ]] || { log "FAIL: signed wallet did not get p2-wallet (sha256 mismatch / not 200)"; bad=1; }
  field=$(jq -r .reason <<< "${r2#* }" 2>/dev/null || true)
  { [ "${r2%% *}" = 403 ] && [ "$field" = unsigned ]; } || { log "FAIL: unsigned image expected 403 unsigned"; bad=1; }
  field=$(jq -r .reason <<< "${r3#* }" 2>/dev/null || true)
  { [ "${r3%% *}" = 403 ] && [ "$field" = kms-denied ]; } || { log "FAIL: web image asking wallet expected 403 kms-denied"; bad=1; }
  [ "$bad" = 0 ] || die "smoke test failed (pods kept for inspection: kubectl -n kbdemo get pod -l role=kb-client)"
  state_set LP_SMOKE_OK "$(smoke_fp)"
  for pair in lp-smoke-wallet lp-smoke-unsigned lp-smoke-web; do kubectl -n kbdemo delete pod "$pair" --wait=false >/dev/null 2>&1 || true; done
  log "smoke test passed: signed 200 (sha256 == p2-wallet), unsigned 403 unsigned, web->wallet 403 kms-denied"
}

# ====================================================================================================== stop-builder
probe_stop_builder() {
  local s
  s=$(builder_state)
  case "$s" in
    ""|stopped|stopping|terminated|shutting-down) P_RESULT=SKIP; P_MSG="build host ${P2_BUILDER_ID:-none}: ${s:-none}" ;;
    *) P_RESULT=FIX; P_MSG="stop build host $P2_BUILDER_ID ($s); stopped, not terminated: the EKS source volume stays attached" ;;
  esac
}
do_stop_builder() { aws ec2 stop-instances --instance-ids "$P2_BUILDER_ID" --query 'StoppingInstances[0].CurrentState.Name' --output text >&2; aws ec2 wait instance-stopped --instance-ids "$P2_BUILDER_ID"; }

# ====================================================================================================== main
preflight() {
  local v who acct pol cl="" rc
  v=$(aws --version 2>&1 | head -1)
  case "$v" in
    aws-cli/2.*) ;;
    *) if [ "$DRY" = 1 ] || [ -n "${LP_ALLOW_AWSCLI_V1:-}" ]; then log "WARNING: AWS CLI is not v2 ($v); lp/00-env-check.sh prints the offline install steps"
       else die "AWS CLI v2 required (found: $v). See lp/00-env-check.sh for the offline install recipe (or LP_ALLOW_AWSCLI_V1=1 at your own risk)"; fi ;;
  esac
  command -v jq >/dev/null || die "jq not found"
  command -v "$COSIGN" >/dev/null || die "cosign ($COSIGN) not found"
  command -v kubectl >/dev/null || log "WARNING: kubectl not found; steps nodegroup/ns/smoke will fail"
  who=$(aws sts get-caller-identity --query Arn --output text) || die "aws sts get-caller-identity failed"
  acct=$(aws sts get-caller-identity --query Account --output text)
  [ "$acct" = "$ACCOUNT" ] || die "credentials are for account $acct but lp.env says $ACCOUNT"
  q pol aws iam get-policy --policy-arn "$BOUNDARY_ARN" --query Policy.Arn --output text
  if [ -z "$pol" ]; then
    if [ "$DRY" = 1 ]; then log "WARNING: permissions boundary policy $BOUNDARY_ARN not found (a real run stops here: the administrator must run lp/admin/apply-policies.sh first)"
    else die "permissions boundary policy $BOUNDARY_ARN not found: the administrator must run lp/admin/apply-policies.sh first"; fi
  fi
  q cl aws eks describe-cluster --name "$CLUSTER" --query cluster.status --output text
  [ -n "$cl" ] || die "cluster $CLUSTER not found in $REGION"
  rc=0; lp_kube_ctx_check || rc=$?
  case $rc in
    0) say "kubectl: $LP_KUBE_MSG" ;;
    1) die "$LP_KUBE_MSG" ;;
    *) log "WARNING: $LP_KUBE_MSG; steps nodegroup/ns/smoke need kubectl on cluster $CLUSTER" ;;
  esac
  say "caller $who | account $ACCOUNT | region $REGION | cluster $CLUSTER ($cl) | PREFIX $PREFIX | boundary $PREFIX-boundary"
}
say() { printf '%s\n' "$*"; }
on_exit() {
  local rc=$?
  rm -rf "$STATE/docker-config"   # ECR registry token written by ecr_auth (also after a dry-run / failure)
  if [ $rc -ne 0 ] && [ -n "$CURRENT_STEP" ]; then
    log "stopped in step '$CURRENT_STEP' (rc=$rc). Fix the cause, then resume: lp/10-deploy.sh --from $CURRENT_STEP   (or run the script again)"
  fi
}
trap on_exit EXIT

run_step() {
  local s="$1" fn="${1//-/_}"
  CURRENT_STEP="$s"; P_RESULT=""; P_MSG=""
  "probe_$fn"
  case "$P_RESULT" in
    SKIP) printf '%-8s %-14s %s\n' SKIP "$s" "$P_MSG"; N_SKIP=$((N_SKIP + 1)) ;;
    CREATE|FIX|RESUME)
      if [ "$DRY" = 1 ]; then printf '%-8s %-14s %s\n' "WOULD-$P_RESULT" "$s" "$P_MSG"; N_WORK=$((N_WORK + 1))
      else
        printf '%-8s %-14s %s\n' "$P_RESULT" "$s" "$P_MSG"
        "do_$fn"
        printf '%-8s %-14s\n' DONE "$s"; N_WORK=$((N_WORK + 1))
      fi ;;
    *) die "internal error: probe of step $s returned '$P_RESULT'" ;;
  esac
  CURRENT_STEP=""
}

summary() {
  say ""
  say "== summary"
  say "node group     : $NG (cluster $CLUSTER), AMI ${P2_PROD_AMI:-?}, node role ${P2_NODE_ROLE_ARN:-?}"
  say "PCR4 (approved): ${P2_PROD_PCR4:-?}"
  say "PCR12 / PCR13  : all-zero (bound in the key policy)"
  say "release key    : ${P2_RELEASE_KEY_ARN:-?}"
  say "sign key       : ${SIGN_KEY_ARN:-?} (public key: broker/cosign.pub)"
  say "demo images    : wallet ${DEMO_WALLET:-?}"
  say "                 web    ${DEMO_WEB:-?}"
  say "                 unsigned ${DEMO_UNSIGNED:-?}"
  say "demo secrets   : $PREFIX/p2-wallet (app=wallet), $PREFIX/p2-web (app=web); plaintext references in .state/p2-wallet.txt, .state/p2-web.txt"
  say "verify         : kubectl get node -l eks.amazonaws.com/nodegroup=$NG"
  say "                 aws ec2 get-console-output --instance-id <node> --latest --output text | grep EKSNTPM-EVIDENCE"
  say "                 lp/10-deploy.sh --only smoke --force"
  say "add a secret   : printf '%s' '<value>' > .state/p2-<name>.txt; SEAL_KEY_ARN=${P2_RELEASE_KEY_ARN:-<release key>} ci/seal-secret.sh p2-<name> <app> .state/p2-<name>.txt"
  say "                 (no rebuild: the broker maps request <name> to $PREFIX/p2-<name>)"
  say "clean up       : lp/90-cleanup.sh --dry-run ; lp/90-cleanup.sh --yes"
}

[ -z "${TEST_SOURCE_ONLY:-}" ] || return 0   # (tests: source the functions without running)
N_SKIP=0; N_WORK=0
say "# lp/10-deploy.sh $([ "$DRY" = 1 ] && echo --dry-run || echo run) $(date -u +%FT%TZ)${FROM:+ --from $FROM}${ONLY:+ --only $ONLY}"
preflight
started=0
for s in $STEPS; do
  if [ -n "$ONLY" ]; then [ "$s" = "$ONLY" ] || continue
  elif [ -n "$FROM" ] && [ "$started" = 0 ]; then [ "$s" = "$FROM" ] || continue; fi
  started=1
  run_step "$s"
done
say ""
if [ "$DRY" = 1 ]; then say "dry-run: $N_SKIP step(s) would be skipped, $N_WORK step(s) would do work; nothing was changed"
else say "deploy: $N_SKIP step(s) skipped, $N_WORK step(s) did work"; fi
[ "$DRY" = 1 ] || [ "$N_WORK" -gt 0 ] || [ -n "$ONLY" ] || say "(second run: 0 changes)"
if [ "$DRY" = 0 ] && { [ -z "$ONLY" ] || [ "$ONLY" = smoke ]; }; then summary; fi
