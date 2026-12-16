#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # variables used by sourced files, remote scripts or kept for readability; unused loop counters
# end-to-end on the phase-2 PRODUCTION node image (node group eksntpm-p2-prod, broker baked into the image).
# usage: bash phase2/tests/e2e-p2.sh [case...]      no args = c1 ... c8 (c7 REBOOTS the prod node; c8 checks that reboot)
#   bash phase2/tests/e2e-p2.sh 2>&1 | tee phase2/out/e2e-p2-<ts>.log ; summary table -> NEW file phase2/out/e2e-p2-run-<ts>.md
#   (an existing summary file is never overwritten)
# Patterns from tests/e2e.sh: client pods in kbdemo (k8s/client-pod.sh, NODEGROUP=eksntpm-p2-prod + nodeSelector
# eksntpm-variant=prod), hostPath /run/key-broker/sock read-only at /kb; a 200 body is hashed INSIDE the pod (sha256 + bytes),
# plaintext is never printed. KMS calls made by this script use --query KeyId (a wrong success would not print plaintext).
# c5 starts ONE short-lived attacker pod in the phase-1 namespace key-broker (SA key-broker = phase-1 Pod Identity
# credentials, read-only attack attempt) on the phase-1 node group and deletes it again.
source "$(dirname "$0")/../../infra/lib.sh"
set +e
NS=kbdemo; BNS=key-broker; NG=${P2_PROD_NODEGROUP:-eksntpm-p2-prod}; KEY="$P2_RELEASE_KEY_ARN"
OUT="$ROOT/phase2/out"; mkdir -p "$OUT"; SUM="$OUT/e2e-p2-run-$(date -u +%Y%m%dT%H%M%SZ).md"
RESULTS=""; FAILED=0
now()  { date -u +%Y-%m-%dT%H:%M:%SZ; }
pass() { echo "CASE $1 PASS $2"; RESULTS="$RESULTS$1|PASS|$2"$'\n'; }
fail() { echo "CASE $1 FAIL $2"; RESULTS="$RESULTS$1|FAIL|$2"$'\n'; FAILED=1; }
sha()  { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | awk '{print $1}'; }
WALLET_SHA=$(sha "$STATE/p2-wallet.txt"); WEB_SHA=$(sha "$STATE/p2-web.txt")
XD="explicit deny in a resource-based policy"

client_yaml() {   # client_yaml <name> <image>: k8s/client-pod.sh + nodeSelector eksntpm-variant=prod
  NODEGROUP="$NG" "$ROOT/k8s/client-pod.sh" "$1" "$2" | sed 's/^  nodeSelector: {/  nodeSelector: {eksntpm-variant: prod, /'
}
new_pod() {
  kubectl -n "$NS" delete pod "$1" --ignore-not-found --wait=true >/dev/null 2>&1
  client_yaml "$1" "$2" | kubectl apply -f - >/dev/null || return 1
  kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout=300s >/dev/null || return 1
  echo "  pod $1 node=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.spec.nodeName}') image=$2"
}
ensure_pod() {
  local img ready
  img=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.spec.containers[0].image}' 2>/dev/null)
  ready=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  node=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.spec.nodeName}' 2>/dev/null)
  if [ "$img" = "$2" ] && [ "$ready" = True ] && [ -n "$node" ] && \
     [ "$(kubectl get node "$node" -o jsonpath='{.metadata.labels.eksntpm-variant}' 2>/dev/null)" = prod ]; then
    echo "  pod $1 (reused) node=$node image=$2"; return 0; fi
  new_pod "$1" "$2"
}
ask() {   # ask <pod> <secret> -> "<code> sha256=<hex> bytes=<n>" or "<code> <json>"
  kubectl -n "$NS" exec "$1" -- sh -c 'c=$(curl -s -o /tmp/kb.out -w "%{http_code}" --unix-socket /kb/broker.sock http://x/v1/secrets/'"$2"')
    if [ "$c" = 200 ]; then echo "$c sha256=$(sha256sum < /tmp/kb.out | cut -d" " -f1) bytes=$(wc -c < /tmp/kb.out)"
    else echo "$c $(cat /tmp/kb.out)"; fi; rm -f /tmp/kb.out' 2>&1
}
code_of()  { echo "${1%% *}"; }
field_of() { local b="${1#* }"; jq -r ".$2 // empty" <<< "$b" 2>/dev/null; }
expect_allow() { local r; r=$(ask "$1" "$2"); echo "  ask $1 $2 -> $r"; LAST="$r"; [[ "$r" == "200 sha256=$3 "* ]]; }
expect_deny()  { local r; r=$(ask "$1" "$2"); echo "  ask $1 $2 -> $r"; LAST="$r"
  [ "$(code_of "$r")" = "$3" ] && [ "$(field_of "$r" reason)" = "$4" ] && { [ -z "${5:-}" ] || [ "$(field_of "$r" detail)" = "$5" ]; }; }
prod_node() { kubectl get node -l eksntpm-variant=prod,eks.amazonaws.com/nodegroup="$NG" -o json |
  jq -r '[.items[] | select(.spec.unschedulable != true)
          | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))][0]
         | if . == null then "" else "\(.metadata.name) \(.spec.providerID | split("/") | last) \(.status.nodeInfo.bootID)" end'; }

c1() { echo "== c1: DEMO_WALLET asks wallet"
  ensure_pod p2e-wallet "$DEMO_WALLET" || { fail c1 "pod not Ready"; return; }
  if expect_allow p2e-wallet wallet "$WALLET_SHA"; then pass c1 "200, sha256=$WALLET_SHA == .state/p2-wallet.txt"
  else fail c1 "got: $LAST"; fi; }
c2() { echo "== c2: DEMO_UNSIGNED asks wallet"
  ensure_pod p2e-unsigned "$DEMO_UNSIGNED" || { fail c2 "pod not Ready"; return; }
  if expect_deny p2e-unsigned wallet 403 unsigned; then pass c2 "403 reason=unsigned"; else fail c2 "got: $LAST"; fi; }
c3() { echo "== c3: DEMO_OTHERKEY asks wallet"
  ensure_pod p2e-otherkey "$DEMO_OTHERKEY" || { fail c3 "pod not Ready"; return; }
  if expect_deny p2e-otherkey wallet 403 bad-signature; then pass c3 "403 reason=bad-signature ($(field_of "$LAST" detail))"
  else fail c3 "got: $LAST"; fi; }
c4() { echo "== c4: DEMO_WEB asks wallet, then web"
  ensure_pod p2e-web "$DEMO_WEB" || { fail c4 "pod not Ready"; return; }
  local ok1=0 ok2=0 first
  expect_deny p2e-web wallet 403 kms-denied InvalidCiphertextException && ok1=1; first="$LAST"
  expect_allow p2e-web web "$WEB_SHA" && ok2=1
  if [ $ok1 = 1 ] && [ $ok2 = 1 ]; then pass c4 "web->wallet 403 kms-denied/InvalidCiphertextException; web->web 200 sha256=$WEB_SHA == .state/p2-web.txt"
  else fail c4 "web->wallet: $first | web->web: $LAST"; fi; }
c5() { echo "== c5: no attestation: operator Decrypt; phase-1 broker role (SA key-broker) Decrypt on the p2 key"
  local me d1 r1 pod=eksntpm-p2-attacker caller d2
  me=$(aws sts get-caller-identity --query Arn --output text)
  d1=$(aws kms decrypt --key-id "$KEY" --ciphertext-blob "fileb://$STATE/p2-wallet.ct" --encryption-context app=wallet \
        --query KeyId --output text 2>&1); echo "  operator $me kms decrypt -> $d1"
  r1=$(aws kms re-encrypt --ciphertext-blob "fileb://$STATE/p2-wallet.ct" --source-encryption-context app=wallet \
        --destination-key-id "$KEY" --query KeyId --output text 2>&1); echo "  operator kms re-encrypt -> $r1"
  kubectl -n "$BNS" delete pod "$pod" --ignore-not-found --wait=true >/dev/null 2>&1
  kubectl -n "$BNS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $pod, namespace: $BNS, labels: {project: $PREFIX, role: attacker}}
spec:
  serviceAccountName: key-broker
  nodeSelector: {nitrotpm: "true", eks.amazonaws.com/nodegroup: ${NODEGROUP:-eksntpm-tpm}}
  tolerations: [{key: nitrotpm, operator: Equal, value: "true", effect: NoSchedule}]
  terminationGracePeriodSeconds: 1
  containers:
  - {name: cli, image: public.ecr.aws/aws-cli/aws-cli, command: ["sleep", "infinity"]}
YAML
  if kubectl -n "$BNS" wait --for=condition=Ready "pod/$pod" --timeout=180s >/dev/null; then
    kubectl -n "$BNS" exec -i "$pod" -- sh -c 'cat > /tmp/w.ct' < "$STATE/p2-wallet.ct"
    caller=$(kubectl -n "$BNS" exec "$pod" -- aws sts get-caller-identity --query Arn --output text 2>&1)
    d2=$(kubectl -n "$BNS" exec "$pod" -- aws kms decrypt --key-id "$KEY" --ciphertext-blob fileb:///tmp/w.ct \
          --encryption-context app=wallet --region "$REGION" --query KeyId --output text 2>&1)
    echo "  attacker pod caller $caller kms decrypt -> $d2"
  else caller="pod not Ready"; fi
  kubectl -n "$BNS" delete pod "$pod" --wait=false >/dev/null 2>&1
  if [[ "$d1" == *AccessDeniedException*"$XD"* ]] && [[ "$r1" == *AccessDeniedException*"$XD"* ]] && \
     [[ "$caller" == *"assumed-role/${BROKER_ROLE_ARN##*/}/"* ]] && [[ "$d2" == *AccessDeniedException*"$XD"* ]]; then
    pass c5 "operator Decrypt/ReEncrypt -> AccessDeniedException ($XD); phase-1 role ${BROKER_ROLE_ARN##*/} Decrypt -> AccessDeniedException ($XD)"
  else fail c5 "operator: $d1 | re-encrypt: $r1 | caller: $caller | phase-1 role: ${d2:-}"; fi; }
c6() { echo "== c6: old image: approved PCR4 list = current prod build only, previous approved PCR4(s) absent, every Deny statement present"
  local pol p4 p12 p13 d4 d13 sids old oldok=1 olds=""
  pol=$(aws kms get-key-policy --key-id "$KEY" --policy-name default --query Policy --output text)
  p4=$(jq -c '[.Statement[] | select(.Sid=="AllowAttestedDecryptByP2Node") | .Condition.StringEqualsIgnoreCase."kms:RecipientAttestation:NitroTPMPCR4"] | flatten' <<< "$pol")
  p12=$(jq -c '[.Statement[] | select(.Sid=="AllowAttestedDecryptByP2Node") | .Condition.StringEqualsIgnoreCase."kms:RecipientAttestation:NitroTPMPCR12"] | flatten' <<< "$pol")
  p13=$(jq -c '[.Statement[] | select(.Sid=="AllowAttestedDecryptByP2Node") | .Condition.StringEqualsIgnoreCase."kms:RecipientAttestation:NitroTPMPCR13"] | flatten' <<< "$pol")
  d4=$(jq -c '[.Statement[] | select(.Sid=="DenyDecryptWithoutApprovedPCR4") | .Condition.StringNotEqualsIgnoreCase."kms:RecipientAttestation:NitroTPMPCR4"] | flatten' <<< "$pol")
  d13=$(jq -c '[.Statement[] | select(.Sid=="DenyDecryptWithoutApprovedPCR13") | .Condition.StringNotEqualsIgnoreCase."kms:RecipientAttestation:NitroTPMPCR13"] | flatten' <<< "$pol")
  sids=$(jq -r '[.Statement[] | select(.Effect=="Deny") | .Sid] | sort | join(",")' <<< "$pol")
  echo "  Allow PCR4=$p4"; echo "  Allow PCR12=$p12"; echo "  Allow PCR13=$p13"; echo "  Deny PCR4 (NotEquals)=$d4"
  echo "  Deny PCR13 (NotEquals)=$d13"; echo "  Deny Sids=$sids"; echo "  approved prod ref PCR4=$P2_PROD_PCR4"
  # previously approved PCR4 values (only checked when known): P2_PREV_PCR4 (the build approved before the current one), P2_PROD1_PCR4
  for old in ${P2_PREV_PCR4:-} ${P2_PROD1_PCR4:-}; do
    echo "  previous PCR4 ${old:0:8}... in policy: $([[ "$pol" == *"$old"* ]] && echo YES || echo no)"
    [[ "$pol" == *"$old"* ]] && oldok=0; olds="$olds ${old:0:8}..."; done
  local want="DenyDecryptExceptNodeRole,DenyDecryptWithoutAppContext,DenyDecryptWithoutApprovedPCR12,DenyDecryptWithoutApprovedPCR13,DenyDecryptWithoutApprovedPCR4,DenyReEncryptFrom"
  # source-VPC binding (optional, 70-release-key.sh VPC_BIND=...): its Deny is expected only when VPC_BIND is set
  [ -n "${VPC_BIND:-}" ] && want=$(tr , '\n' <<< "$want,DenyDecryptOutsideVpc" | sort | paste -sd, -)
  local have="$sids"; [ -z "${VPC_BIND:-}" ] && have=$(tr , '\n' <<< "$sids" | grep -vx DenyDecryptOutsideVpc | paste -sd, -)
  if [ "$p4" = "[\"$P2_PROD_PCR4\"]" ] && [ "$d4" = "[\"$P2_PROD_PCR4\"]" ] && [ "$p12" = "[\"$P2_PROD_PCR12\"]" ] && \
     [ "$p13" = "[\"$P2_PROD_PCR13\"]" ] && [ "$d13" = "[\"$P2_PROD_PCR13\"]" ] && [ $oldok = 1 ] && [ "$have" = "$want" ]; then
    pass c6 "Allow/Deny PCR4 == [${P2_PROD_PCR4:0:8}...] only, PCR13 == [${P2_PROD_PCR13:0:8}...], previous${olds:- (none set)} absent, Deny statements kept: $sids"
  else fail c6 "PCR4=$p4 PCR12=$p12 PCR13=$p13 denyPCR4=$d4 denyPCR13=$d13 oldok=$oldok sids=$sids (want $want)"; fi; }
c7() { echo "== c7: reboot the prod node -> Ready again -> new client pod -> 200; CloudTrail recipient PCR4 == approved prod ref"
  local n iid boot n2 iid2 boot2 t0 r ok=0 ct
  read -r n iid boot <<< "$(prod_node)"; echo "  node $n $iid bootID=$boot"
  [ -n "$iid" ] && [ "$iid" != null ] || { fail c7 "no Ready prod node"; return; }
  C7_IID=$iid; C7_BOOT0=$boot; C7_UUID0=$(evidence_block "$iid" "$boot" | datadisk_uuid)   # for c8
  echo "  data-disk fs UUID before reboot (console evidence of boot $boot): ${C7_UUID0:-?}"
  t0=$(now); aws ec2 reboot-instances --instance-ids "$iid" && echo "  reboot-instances $iid at $t0"
  for _ in $(seq 1 90); do sleep 10
    read -r n2 iid2 boot2 <<< "$(prod_node)"
    [ "$iid2" = "$iid" ] && [ -n "$boot2" ] && [ "$boot2" != "$boot" ] && break; done
  echo "  after reboot: node $n2 $iid2 bootID=$boot2 Ready ($(now))"
  [ "$iid2" = "$iid" ] && [ "$boot2" != "$boot" ] || { fail c7 "node did not come back Ready with a new bootID"; return; }
  C7_BOOT2=$boot2; C7_T0=$t0; C7_NODE=$n2
  new_pod p2e-wallet-reboot "$DEMO_WALLET" || { fail c7 "client pod not Ready after reboot"; return; }
  for _ in $(seq 1 24); do r=$(ask p2e-wallet-reboot wallet); [[ "$r" == 200* ]] && break; echo "  (retry: $r)"; sleep 5; done
  echo "  ask p2e-wallet-reboot wallet -> $r"
  [[ "$r" == "200 sha256=$WALLET_SHA "* ]] && ok=1
  echo "  CloudTrail kms:Decrypt on the p2 key by $iid since $t0 (delivery lag up to ~15 min)"
  for _ in $(seq 1 30); do
    ct=$(aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=Decrypt --start-time "$t0" \
          --query 'Events[].CloudTrailEvent' --output json | jq -r '.[]' | jq -c --arg i "$iid" --arg k "$KEY" 'select(.eventName=="Decrypt") | select(any(.resources[]?; .ARN==$k))
          | select(.additionalEventData.recipient.attestationDocumentModuleId // "" | startswith($i))
          | {t:.eventTime, err:.errorCode, who:.userIdentity.arn, ctx:.requestParameters.encryptionContext,
             recipientPCR4:.additionalEventData.recipient.attestationDocumentNitroTpmPCR4,
             recipientPCR12:.additionalEventData.recipient.attestationDocumentNitroTpmPCR12}')
    grep -q '"ctx":{"app":"wallet"}' <<< "$ct" && break; sleep 30; done
  echo "$ct" | sed 's/^/  ct: /'
  local hit; hit=$(jq -r --arg p "$P2_PROD_PCR4" 'select(.ctx.app=="wallet" and .err==null and .recipientPCR4==$p) | .t' <<< "$ct" | head -1)
  if [ $ok = 1 ] && [ -n "$hit" ]; then pass c7 "rebooted $iid (new bootID), Ready, new pod 200 sha256 match; CloudTrail $hit recipient PCR4 == approved prod ref ${P2_PROD_PCR4:0:8}..."
  else fail c7 "ask: $r | CloudTrail wallet hit with approved PCR4: ${hit:-none}"; fi; }

# console evidence block (EKSNTPM-EVIDENCE begin ... end) of boot <bootID> of instance <iid>; empty if not (yet) on the console
evidence_block() { aws ec2 get-console-output --latest --instance-id "$1" --query Output --output text 2>/dev/null |
  awk -v b="$2" '/EKSNTPM-EVIDENCE begin / {on = index($0, "boot_id=" b) > 0} on {print} on && /EKSNTPM-EVIDENCE end/ {on = 0}'; }
# fs UUID of the eksntpm-data mapping from the evidence's `lsblk -f` of the data disk
datadisk_uuid() { grep -A3 'EKSNTPM-EVIDENCE data disk: backing device' | grep 'eksntpm-data' |
  grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1; }
c8() { echo "== c8: pre-seed resistance: after the c7 reboot the data disk is a NEW dm-crypt mapping (per-boot random key) with a NEW empty fs; containerd root starts empty (image re-pulled)"
  local iid boot t0 ev tbl ent uuid pulls i node
  iid=${C7_IID:-}; boot=${C7_BOOT2:-}; t0=${C7_T0:-}; node=${C7_NODE:-}
  if [ -z "$iid" ]; then read -r node iid boot <<< "$(prod_node)"; t0=$(date -u -v-60M +%FT%TZ 2>/dev/null || date -u -d '-60 min' +%FT%TZ)
    echo "  (standalone: current prod node $iid boot $boot, events since $t0; no pre-reboot UUID)"; fi
  [ -n "$iid" ] && [ -n "$boot" ] || { fail c8 "no prod node"; return; }
  for i in $(seq 1 40); do ev=$(evidence_block "$iid" "$boot"); grep -q 'EKSNTPM-EVIDENCE end' <<< "$ev" && break; sleep 15; done
  echo "$ev" | grep -E 'begin|data disk|eksntpm-data|tpm2_pcrread|sha384|  (4|7|12|13) *:' | sed 's/^.*EKSNTPM-EVIDENCE /  ev: /'
  tbl=$(grep -o 'data disk: dmsetup table eksntpm-data: .*' <<< "$ev" | head -1 | sed 's/.*eksntpm-data: //' | tr -d '\r')
  # entries are counted by eksntpm-data-disk on the REAL bind source of /var/lib/containerd (same bindsrc() as the bind
  # mount; it also checks that this source is what is mounted there and dies on a listing error)
  local eline src fsroot req
  eline=$(grep -o 'eksntpm-data-disk: containerd root entries after mount: .*' <<< "$ev" | head -1 | tr -d '\r')
  ent=$(sed -n 's/.*entries after mount: \([0-9]*\) .*/\1/p' <<< "$eline")
  src=$(sed -n 's/.*(bind source \([^,]*\),.*/\1/p' <<< "$eline")
  fsroot=$(sed -n 's/.* fsroot \([^)]*\)).*/\1/p' <<< "$eline")
  req=$(grep -o 'data disk: containerd Requires=.*' <<< "$ev" | head -1 | tr -d '\r')
  echo "  containerd root: entries=$ent bind source=$src fsroot=$fsroot | $req"
  uuid=$(datadisk_uuid <<< "$ev")
  pulls=$(kubectl -n "$NS" get events -o json | jq -r --arg t "$t0" --arg n "$node" --arg img "${DEMO_WALLET#*@}" '.items[]
          | select(.reason=="Pulling") | select((.source.host // .reportingInstance // "") == $n) | select((.lastTimestamp // .eventTime // "") >= $t) | select(.message | contains($img))
          | "\(.lastTimestamp // .eventTime) \(.involvedObject.name): \(.message)"')
  echo "  kubelet Pulling events for DEMO_WALLET on $node since $t0:"; echo "${pulls:-  (none)}" | sed 's/^/    /'
  echo "  dm table=$tbl entries=$ent uuid before=${C7_UUID0:-?} after=${uuid:-?}"
  if [[ "$tbl" =~ ^0\ [0-9]+\ crypt$ ]] && [ "$ent" = 0 ] && [ "$src" = /mnt/data/var_lib_containerd ] && \
     [ "$fsroot" = /var_lib_containerd ] && [[ "$req" == *"Requires="*eksntpm-data-disk.service*"After has eksntpm-data-disk: 1" ]] && \
     [ -n "$uuid" ] && [ -n "$pulls" ] && \
     { [ -z "${C7_UUID0:-}" ] || [ "$uuid" != "$C7_UUID0" ]; }; then
    pass c8 "boot $boot: eksntpm-data = '$tbl' (fresh random key), containerd root /mnt/data/var_lib_containerd (bind source of /var/lib/containerd) entries after mount 0, containerd Requires+After eksntpm-data-disk, new fs UUID ${uuid:0:8}... (before ${C7_UUID0:0:8}), DEMO_WALLET re-pulled after reboot"
  else fail c8 "table='$tbl' entries='$ent' src='$src' fsroot='$fsroot' req='$req' uuid='$uuid' before='${C7_UUID0:-}' pulls='${pulls:0:200}'"; fi; }

CASES=${*:-c1 c2 c3 c4 c5 c6 c7 c8}
echo "== e2e-p2 start $(now) key=$KEY nodegroup=$NG approved PCR4=$P2_PROD_PCR4 node: $(prod_node)"
for c in $CASES; do "$c"; done
echo "== e2e-p2 end $(now)"
{
  echo "# phase-2 e2e on the approved prod image ${P2_PROD_AMI:-?} ($(now))"; echo
  echo "AMI ${P2_PROD_AMI:-?}, approved PCR4 ${P2_PROD_PCR4:0:16}..., key $KEY, node group $NG. Log: ${E2E_LOG:-stdout}"; echo
  echo "| case | result | detail |"; echo "|---|---|---|"
  printf '%s' "$RESULTS" | awk -F'|' '{d=$3; for(i=4;i<=NF;i++) d=d"|"$i; gsub(/\|/,"\\|",d); print "| "$1" | "$2" | "d" |"}'
} > "$SUM.part"
if [ "${*:-}" = "" ]; then mv "$SUM.part" "$SUM"; echo "summary -> $SUM"; else cat "$SUM.part"; rm -f "$SUM.part"; fi
exit $FAILED
