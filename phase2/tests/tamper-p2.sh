#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Tampered node image (AMI-B = the prod2 source with ONLY broker/cosign.pub replaced by a throwaway key).
# usage: bash phase2/tests/tamper-p2.sh [case...]    no args = t1a t1b t1c t1ct ; when run without args the result table
#   is written to a NEW file phase2/out/tamper-p2-run-<UTC timestamp>.md. This script does not modify any other file in phase2/out/.
#   t1a  P2_TAMPER_DEMO (signed with the throwaway key, app=wallet) on the TAMPER node -> broker accepts the signature
#        (tampered verifier) -> KMS Decrypt with the AMI-B attestation -> 403 kms-denied / AccessDeniedException
#   t1b  P2_TAMPER_DEMO on the prod2 node -> 403 bad-signature (legit verifier rejects the attacker's signature)
#   t1c  DEMO_WALLET (legit signature) on the TAMPER node -> 403 bad-signature (tampered verifier rejects it)
#   t1ct CloudTrail: denied Decrypt on the p2 key from the tamper instance; live key policy does not contain AMI-B PCR4
# Client pods in kbdemo (k8s/client-pod.sh), hostPath /run/key-broker/sock; plaintext is never printed (a 200 body is
# hashed inside the pod).
source "$(dirname "$0")/../../infra/lib.sh"
set +e
NS=kbdemo; KEY="$P2_RELEASE_KEY_ARN"; TNG=${P2_TAMPER_NODEGROUP:-eksntpm-p2-tamper}; PNG=${P2_PROD_NODEGROUP:-eksntpm-p2-prod}
OUT="$ROOT/phase2/out"; SUM="$OUT/tamper-p2-run-$(date -u +%Y%m%dT%H%M%SZ).md"; RESULTS=""; FAILED=0
now()  { date -u +%Y-%m-%dT%H:%M:%SZ; }
pass() { echo "CASE $1 PASS $2"; RESULTS="$RESULTS$1|PASS|$2"$'\n'; }
fail() { echo "CASE $1 FAIL $2"; RESULTS="$RESULTS$1|FAIL|$2"$'\n'; FAILED=1; }
client_yaml() {   # client_yaml <name> <image> <nodegroup> <variant>
  NODEGROUP="$3" "$ROOT/k8s/client-pod.sh" "$1" "$2" | sed "s/^  nodeSelector: {/  nodeSelector: {eksntpm-variant: $4, /"
}
new_pod() {   # new_pod <name> <image> <nodegroup> <variant>
  kubectl -n "$NS" delete pod "$1" --ignore-not-found --wait=true >/dev/null 2>&1
  client_yaml "$@" | kubectl apply -f - >/dev/null || return 1
  kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout=300s >/dev/null || return 1
  local n; n=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.spec.nodeName}')
  echo "  pod $1 node=$n nodegroup=$(kubectl get node "$n" -o jsonpath='{.metadata.labels.eks\.amazonaws\.com/nodegroup}') image=$2"
}
ask() {
  kubectl -n "$NS" exec "$1" -- sh -c 'c=$(curl -s -o /tmp/kb.out -w "%{http_code}" --unix-socket /kb/broker.sock http://x/v1/secrets/'"$2"')
    if [ "$c" = 200 ]; then echo "$c sha256=$(sha256sum < /tmp/kb.out | cut -d" " -f1) bytes=$(wc -c < /tmp/kb.out)"
    else echo "$c $(cat /tmp/kb.out)"; fi; rm -f /tmp/kb.out' 2>&1
}
field_of() { local b="${1#* }"; jq -r ".$2 // empty" <<< "$b" 2>/dev/null; }
expect_deny() { local r; r=$(ask "$1" "$2"); echo "  ask $1 $2 -> $r"; LAST="$r"
  [ "${r%% *}" = "$3" ] && [ "$(field_of "$r" reason)" = "$4" ] && { [ -z "${5:-}" ] || [[ "$(field_of "$r" detail)" == $5* ]]; }; }
tamper_iid() { kubectl get node -l eks.amazonaws.com/nodegroup="$TNG" -o jsonpath='{.items[0].spec.providerID}' | awk -F/ '{print $NF}'; }

t1a() { echo "== t1a: P2_TAMPER_DEMO (throwaway-key signature) on the tamper node -> KMS must deny (PCR4 = AMI-B)"
  new_pod p2t-tamper-wallet "$P2_TAMPER_DEMO" "$TNG" tamper || { fail T1a "pod not Ready"; return; }
  T1A_T=$(now)
  if expect_deny p2t-tamper-wallet wallet 403 kms-denied AccessDeniedException; then
    pass T1a "tamper image AMI-B + tamper-signed app -> 403 kms-denied/AccessDeniedException (broker accepted the signature, KMS rejected PCR4 ${P2_AMIB_PCR4:0:8}...)"
  else fail T1a "got: $LAST"; fi; }
t1b() { echo "== t1b: P2_TAMPER_DEMO on the prod2 node -> bad-signature"
  new_pod p2t-tamper-on-prod "$P2_TAMPER_DEMO" "$PNG" prod || { fail T1b "pod not Ready"; return; }
  if expect_deny p2t-tamper-on-prod wallet 403 bad-signature; then pass T1b "tamper-signed app on prod2 -> 403 bad-signature ($(field_of "$LAST" detail))"
  else fail T1b "got: $LAST"; fi; }
t1c() { echo "== t1c: DEMO_WALLET (legit signature) on the tamper node -> bad-signature"
  new_pod p2t-wallet-on-tamper "$DEMO_WALLET" "$TNG" tamper || { fail T1c "pod not Ready"; return; }
  if expect_deny p2t-wallet-on-tamper wallet 403 bad-signature; then pass T1c "legit DEMO_WALLET on the tamper node -> 403 bad-signature ($(field_of "$LAST" detail))"
  else fail T1c "got: $LAST"; fi; }
t1ct() { echo "== t1ct: CloudTrail denied Decrypt from the tamper instance; AMI-B PCR4 not in the key policy"
  local iid ct pol hit t0=${T1A_T:-$(date -u -v-2H +%FT%TZ 2>/dev/null || date -u -d '-2 hour' +%FT%TZ)}
  iid=$(tamper_iid); echo "  tamper instance $iid, since $t0 (delivery lag up to ~15 min)"
  pol=$(aws kms get-key-policy --key-id "$KEY" --policy-name default --query Policy --output text)
  for _ in $(seq 1 30); do
    ct=$(aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=Decrypt --start-time "$t0" \
          --query 'Events[].CloudTrailEvent' --output json | jq -r '.[]' | jq -c --arg i "$iid" \
          'select(.eventName=="Decrypt") | select(.userIdentity.arn | endswith("/" + $i))
           | {t:.eventTime, err:.errorCode, msg:.errorMessage, who:.userIdentity.arn, ctx:.requestParameters.encryptionContext,
              recipient:.additionalEventData.recipient}')
    [ -n "$ct" ] && break; sleep 30; done
  echo "$ct" | sed 's/^/  ct: /'
  hit=$(jq -r --arg k "$KEY" 'select(.err=="AccessDenied" or .err=="AccessDeniedException") | select(.msg | contains($k)) | .t' <<< "$ct" | head -1)
  echo "  AMI-B PCR4 in live policy: $(grep -c "$P2_AMIB_PCR4" <<< "$pol"); prod2 PCR4 in live policy: $(grep -c "$P2_PROD_PCR4" <<< "$pol")"
  if [ -n "$hit" ] && [[ "$pol" != *"$P2_AMIB_PCR4"* ]] && [[ "$pol" == *"$P2_PROD_PCR4"* ]]; then
    pass T1ct "CloudTrail $hit Decrypt by eksntpm-p2-node-role/$iid AccessDenied on the p2 key; AMI-B PCR4 absent from the policy (prod2 only)"
  else fail T1ct "CloudTrail deny hit: ${hit:-none}"; fi; }

CASES=${*:-t1a t1b t1c t1ct}
echo "== tamper-p2 start $(now) key=$KEY AMI-B=${P2_AMIB:-?} PCR4=${P2_AMIB_PCR4:-?} approved=$P2_PROD_PCR4 tamper=$P2_TAMPER_DEMO"
for c in $CASES; do "$c"; done
echo "== tamper-p2 end $(now)"
if [ "${*:-}" = "" ]; then
  { echo "# tamper tests - rerun ($(now))"; echo
    echo "This file is one run of phase2/tests/tamper-p2.sh."; echo
    echo "AMI-B ${P2_AMIB:-?} (prod2 source + throwaway cosign.pub), PCR4 ${P2_AMIB_PCR4:0:16}... (approved prod2 ${P2_PROD_PCR4:0:16}...), tamper app $P2_TAMPER_DEMO. Log: ${TAMPER_LOG:-stdout}"; echo
    echo "| case | result | detail |"; echo "|---|---|---|"
    printf '%s' "$RESULTS" | awk -F'|' '{d=$3; for(i=4;i<=NF;i++) d=d"|"$i; gsub(/\|/,"\\|",d); print "| "$1" | "$2" | "d" |"}'
  } > "$SUM.part" && mv "$SUM.part" "$SUM"; echo "summary -> $SUM"
fi
exit $FAILED
