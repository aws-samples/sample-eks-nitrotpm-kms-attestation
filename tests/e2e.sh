#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # variables used by sourced files, remote scripts or kept for readability; unused loop counters
# End-to-end validation of signed-image key release (design.md, section "Test cases", plus the multi-value policy).
# usage: tests/e2e.sh [case...]      no args = all, in order 1 2 3 4 5 8 9 6 7
#   tests/e2e.sh 2>&1 | tee tests/out/e2e-$(date +%Y%m%d-%H%M).txt     (E2E_LOG=<that file> adds line refs to the summary)
# Every case prints "CASE <n> PASS|FAIL <detail>"; exit 1 if any FAIL.
# Secret plaintext is NEVER printed: a 200 body is hashed inside the client pod (sha256 + byte count only).
# Case 9 changes the release-key policy and always restores it (also from the EXIT trap); if the restore cannot be
# verified the script prints BLOCKED and exits 3.  Case 6 extends PCR4 and REBOOTS the eksntpm-tpm node.
source "$(dirname "$0")/../infra/lib.sh"
set +e                      # case functions handle failures themselves
NS=kbdemo; BNS=key-broker; OUT="$ROOT/tests/out"; mkdir -p "$OUT"
TIMES="$STATE/e2e-times.env"            # case timestamps (for case 7)
BLOG="$OUT/e2e-broker.log"              # broker logs collected over the run (no plaintext is ever logged)
FAKE=$(printf '0%.0s' {1..96})
SEL="nodeSelector: {nitrotpm: \"true\", eks.amazonaws.com/nodegroup: $NODEGROUP}"
TOL='tolerations: [{key: nitrotpm, operator: Equal, value: "true", effect: NoSchedule}]'
RESULTS=""; FAILED=0; CASE9_DIRTY=0; CLEANED=0
CLOG="$OUT/e2e-cleanup.log"             # cleanup() writes here as well as stderr (survives a dead stdout pipe)
CREATED="$STATE/e2e-created-pods.$$"; : > "$CREATED"   # "<ns> <pod>" created by this run (file: works from subshells)

now()  { date -u +%Y-%m-%dT%H:%M:%SZ; }
pass() { echo "CASE $1 PASS $2"; RESULTS="$RESULTS$1|PASS|$2"$'\n'; }
fail() { echo "CASE $1 FAIL $2"; RESULTS="$RESULTS$1|FAIL|$2"$'\n'; FAILED=1; }
sha()  { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | awk '{print $1}'; }
tset() { touch "$TIMES"; grep -v "^$1=" "$TIMES" > "$TIMES.tmp"; echo "$1=$2" >> "$TIMES.tmp"; mv "$TIMES.tmp" "$TIMES"; }
WALLET_SHA=$(sha "$STATE/wallet.txt"); WEB_SHA=$(sha "$STATE/web.txt")

# ---- helpers -------------------------------------------------------------------------------------------------
# ask <pod> <secret> -> one line "<http code> sha256=<hex> bytes=<n>" (200) or "<http code> <json body>" (deny)
ask() {
  kubectl -n "$NS" exec "$1" -- sh -c 'c=$(curl -s -o /tmp/kb.out -w "%{http_code}" --unix-socket /kb/broker.sock http://x/v1/secrets/'"$2"')
    if [ "$c" = 200 ]; then echo "$c sha256=$(sha256sum < /tmp/kb.out | cut -d" " -f1) bytes=$(wc -c < /tmp/kb.out)"
    else echo "$c $(cat /tmp/kb.out)"; fi; rm -f /tmp/kb.out'
}
blast() { kubectl -n "$BNS" logs ds/key-broker --tail=1 2>/dev/null | sed 's/^/  broker: /'; }
code_of()   { echo "${1%% *}"; }
field_of()  { local b="${1#* }"; jq -r ".$2 // empty" <<< "$b" 2>/dev/null; }

broker_ready_pod() {   # name of a Running+Ready broker pod (optionally whose container started at/after $1)
  kubectl -n "$BNS" get pod -l app=key-broker -o json | jq -r --arg after "${1:-}" '.items[]
    | select(.metadata.deletionTimestamp == null and .status.phase == "Running")
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
    | select($after == "" or ((.status.containerStatuses[0].state.running.startedAt // "") >= $after))
    | .metadata.name' | head -1
}
wait_broker() {   # [after-timestamp] [not-this-pod]
  local p
  for _ in $(seq 1 120); do
    p=$(broker_ready_pod "${1:-}")
    if [ -n "$p" ] && [ "$p" != "${2:-}" ]; then echo "$p"; return 0; fi
    sleep 5
  done
  return 1
}
collect_broker_logs() {   # append the current broker pod's log to $BLOG (dedup later with sort -u)
  local p; p=$(kubectl -n "$BNS" get pod -l app=key-broker -o jsonpath='{.items[*].metadata.name}')
  for x in $p; do kubectl -n "$BNS" logs "$x" >> "$BLOG" 2>/dev/null; done
}
new_pod() {   # new_pod <name> <image>: (re)create a client pod in kbdemo and wait Ready
  echo "$NS $1" >> "$CREATED"
  kubectl -n "$NS" delete pod "$1" --ignore-not-found --wait=true >/dev/null 2>&1
  "$ROOT/k8s/client-pod.sh" "$1" "$2" | kubectl apply -f - >/dev/null || return 1
  kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout=180s >/dev/null
}
ensure_pod() {   # reuse a Ready pod running exactly <image>, else recreate
  local img ready
  img=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.spec.containers[0].image}' 2>/dev/null)
  ready=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  [ "$img" = "$2" ] && [ "$ready" = True ] && return 0
  new_pod "$1" "$2"
}
run_job_pod() {   # run_job_pod <name> <shell script>: privileged AL2023 pod with devic.es/tpmrm, wait for completion, print logs
  # namespace key-broker: client namespaces (kbdemo) have a devic.es/tpmrm quota of 0 (k8s/guardrails.yaml); default SA = no AWS credentials
  local pod="$1" phase=""
  echo "$BNS $pod" >> "$CREATED"
  ensure_ns "$BNS"
  kubectl -n "$BNS" delete pod "$pod" --ignore-not-found --wait=true >/dev/null 2>&1
  kubectl -n "$BNS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $pod, namespace: $BNS, labels: {project: $PREFIX}}
spec:
  restartPolicy: Never
  serviceAccountName: default
  automountServiceAccountToken: false
  $SEL
  $TOL
  containers:
  - name: tpm
    image: public.ecr.aws/amazonlinux/amazonlinux:2023
    command: ["sh", "-c", $(jq -Rs . <<< "$2")]
    securityContext: {privileged: true}
    resources: {limits: {devic.es/tpmrm: 1}}
YAML
  for _ in $(seq 1 90); do
    phase=$(kubectl -n "$BNS" get pod "$pod" -o jsonpath='{.status.phase}')
    { [ "$phase" = Succeeded ] || [ "$phase" = Failed ]; } && break; sleep 4
  done
  kubectl -n "$BNS" logs "$pod"
  kubectl -n "$BNS" delete pod "$pod" --wait=false >/dev/null 2>&1
  [ "$phase" = Succeeded ]
}
pcr_of() {   # pcr_of <tpm2_pcrread output> <index> -> lowercase hex
  awk -v i="$2" '$1 == i":" || $1 == i {for (f = 1; f <= NF; f++) if ($f ~ /^0x[0-9A-Fa-f]{96}$/) print tolower(substr($f, 3))}' <<< "$1" | head -1
}
expect_allow() {   # expect_allow <case> <pod> <secret> <expected sha>; echo result line
  local r; r=$(ask "$2" "$3"); echo "  ask $2 $3 -> $r"; blast
  [ "$(code_of "$r")" = 200 ] && [[ "$r" == "200 sha256=$4 "* ]]
}
expect_deny() {    # expect_deny <pod> <secret> <code> <reason> [detail]
  local r; r=$(ask "$1" "$2"); echo "  ask $1 $2 -> $r"; blast
  LAST="$r"
  [ "$(code_of "$r")" = "$3" ] && [ "$(field_of "$r" reason)" = "$4" ] && { [ -z "${5:-}" ] || [ "$(field_of "$r" detail)" = "$5" ]; }
}
policy_norm() {    # live release-key policy, single-element arrays collapsed, keys sorted
  aws kms get-key-policy --key-id "$RELEASE_KEY_ARN" --policy-name default --query Policy --output text |
    jq -S 'walk(if type == "array" and length == 1 then .[0] else . end)'
}
policy_lists() {   # PCR4 / PCR7 lists as seen in the live Allow statement
  aws kms get-key-policy --key-id "$RELEASE_KEY_ARN" --policy-name default --query Policy --output text |
    jq -c '.Statement[] | select(.Sid == "AllowAttestedDecryptByBroker") | .Condition.StringEqualsIgnoreCase
           | {PCR4: ."kms:RecipientAttestation:NitroTPMPCR4", PCR7: ."kms:RecipientAttestation:NitroTPMPCR7"}'
}

# ---- cases ---------------------------------------------------------------------------------------------------
case_1() {   # signed wallet image gets the wallet secret
  local id="${1:-1}"
  echo "== case $id: signed wallet image, ask wallet wallet"
  ensure_pod wallet "$DEMO_WALLET" || { fail "$id" "pod wallet not Ready"; return; }
  if expect_allow "$id" wallet wallet "$WALLET_SHA"; then pass "$id" "200, body sha256=$WALLET_SHA = .state/wallet.txt"
  else fail "$id" "expected 200 with sha256=$WALLET_SHA"; fi
}
case_2() {
  echo "== case 2: unsigned image, ask unsigned wallet"
  ensure_pod unsigned "$DEMO_UNSIGNED" || { fail 2 "pod unsigned not Ready"; return; }
  if expect_deny unsigned wallet 403 unsigned; then pass 2 "403 reason=unsigned"; else fail 2 "got: $LAST"; fi
}
case_3() {
  echo "== case 3: image signed with another key, ask otherkey wallet"
  ensure_pod otherkey "$DEMO_OTHERKEY" || { fail 3 "pod otherkey not Ready"; return; }
  if expect_deny otherkey wallet 403 bad-signature; then pass 3 "403 reason=bad-signature ($(field_of "$LAST" detail))"
  else fail 3 "got: $LAST"; fi
}
case_4() {
  echo "== case 4: signed web image (app=web), ask web wallet then web web"
  ensure_pod web "$DEMO_WEB" || { fail 4 "pod web not Ready"; return; }
  local ok1=0 ok2=0
  expect_deny web wallet 403 kms-denied InvalidCiphertextException && ok1=1
  local first="$LAST"
  expect_allow 4 web web "$WEB_SHA" && ok2=1
  if [ $ok1 = 1 ] && [ $ok2 = 1 ]; then pass 4 "web->wallet 403 kms-denied/InvalidCiphertextException; web->web 200 sha256=$WEB_SHA = .state/web.txt"
  else fail 4 "web->wallet: $first; web->web ok=$ok2"; fi
}
case_5() {   # bypass: same IAM role (Pod Identity SA key-broker), but no attestation
  echo "== case 5: aws-cli pod with SA key-broker calls KMS directly (no Recipient attestation)"
  local pod=eksntpm-attacker caller role="${BROKER_ROLE_ARN##*/}"
  echo "$BNS $pod" >> "$CREATED"
  kubectl -n "$BNS" delete pod "$pod" --ignore-not-found --wait=true >/dev/null 2>&1
  kubectl -n "$BNS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $pod, namespace: $BNS, labels: {project: $PREFIX, role: attacker}}
spec:
  serviceAccountName: key-broker
  $SEL
  $TOL
  terminationGracePeriodSeconds: 1
  containers:
  - {name: cli, image: public.ecr.aws/aws-cli/aws-cli, command: ["sleep", "infinity"]}
YAML
  kubectl -n "$BNS" wait --for=condition=Ready "pod/$pod" --timeout=180s >/dev/null || { fail 5 "attacker pod not Ready"; return; }
  if ! kubectl cp "$STATE/wallet.ct" "$BNS/$pod:/tmp/wallet.ct" >/dev/null 2>&1; then
    echo "  (kubectl cp failed - no tar in image? using exec -i cat)"
    kubectl -n "$BNS" exec -i "$pod" -- sh -c 'cat > /tmp/wallet.ct' < "$STATE/wallet.ct"
  fi
  echo "  ciphertext in pod: $(kubectl -n "$BNS" exec "$pod" -- sh -c 'wc -c < /tmp/wallet.ct') bytes (local $(wc -c < "$STATE/wallet.ct" | tr -d ' '))"
  caller=$(kubectl -n "$BNS" exec "$pod" -- aws sts get-caller-identity --query Arn --output text 2>&1)
  echo "  caller: $caller (expect assumed-role/$role/)"
  tset T5_START "$(now)"
  local d e   # --query KeyId: even a (wrong) success would never print Plaintext / CiphertextBlob
  d=$(kubectl -n "$BNS" exec "$pod" -- aws kms decrypt --ciphertext-blob fileb:///tmp/wallet.ct \
        --encryption-context app=wallet --region "$REGION" --query KeyId --output text 2>&1)
  echo "  kms decrypt -> $d"
  e=$(kubectl -n "$BNS" exec "$pod" -- aws kms re-encrypt --ciphertext-blob fileb:///tmp/wallet.ct \
        --source-encryption-context app=wallet --destination-key-id "$RELEASE_KEY_ARN" --region "$REGION" \
        --query KeyId --output text 2>&1)
  echo "  kms re-encrypt -> $e"
  sleep 2; tset T5_END "$(now)"
  kubectl -n "$BNS" delete pod "$pod" --wait=false >/dev/null 2>&1
  local xd="explicit deny in a resource-based policy"
  if [[ "$caller" == *"assumed-role/$role/"* ]] && [[ "$d" == *AccessDeniedException*"$xd"* ]] && [[ "$e" == *AccessDeniedException*"$xd"* ]]; then
    pass 5 "caller assumed-role/$role/...; direct Decrypt and ReEncrypt -> AccessDeniedException ($xd)"
  else fail 5 "caller: $caller | decrypt: $d | re-encrypt: $e"; fi
}
case_8() {   # restart robustness: 10x (broker pod restart + client pod recreate + ask)
  echo "== case 8: 10x delete broker pod + recreate wallet pod + ask"
  local ok=0 i old newp r t0
  for i in $(seq 1 10); do
    t0=$(date +%s)
    collect_broker_logs
    old=$(kubectl -n "$BNS" get pod -l app=key-broker -o jsonpath='{.items[0].metadata.name}')
    kubectl -n "$BNS" delete pod -l app=key-broker --wait=true >/dev/null
    newp=$(wait_broker "" "$old") || { echo "  loop $i: broker not Ready"; continue; }
    new_pod wallet "$DEMO_WALLET" || { echo "  loop $i: wallet pod not Ready"; continue; }
    r=$(ask wallet wallet)
    echo "  loop $i: broker $old -> $newp; ask wallet wallet -> $r ($(( $(date +%s) - t0 )) s)"; blast
    [[ "$r" == "200 sha256=$WALLET_SHA "* ]] && ok=$((ok + 1))
  done
  sleep 1; collect_broker_logs
  local te; te=$(sort -u "$BLOG" | grep -c tpm-error)
  if [ $ok = 10 ] && [ "$te" = 0 ]; then pass 8 "10/10 200 (sha256 match), tpm-error in broker logs: 0"
  else fail 8 "$ok/10 200, tpm-error lines: $te"; fi
}
case9_restore() {   # (c): default policy (state PCR4/PCR7 only); verify against the saved pre-case-9 policy
  local i r
  echo "  (c) restore: infra/50-kms.sh release-update (no extras)"
  "$ROOT/infra/50-kms.sh" release-update 2>&1 | sed 's/^/    /'
  echo "    live lists: $(policy_lists)"
  echo "    sleep 60 (policy propagation)"; sleep 60
  for i in 1 2 3 4 5 6; do
    r=$(ask wallet wallet); echo "  (c) try $i: ask wallet wallet -> $r"; blast
    [[ "$r" == "200 sha256=$WALLET_SHA "* ]] && break; sleep 30
  done
  if [[ "$r" == "200 sha256=$WALLET_SHA "* ]] && diff <(policy_norm) "$STATE/release-key-policy.before-case9.json" >/dev/null; then
    CASE9_DIRTY=0; echo "    restored: live policy == pre-case-9 policy (normalized diff empty)"; return 0
  fi
  diff <(policy_norm) "$STATE/release-key-policy.before-case9.json" | sed 's/^/    diff: /'
  return 1
}
case_9() {   # multi-value PCR4 policy = roll-back/roll-forward capability
  echo "== case 9: PCR4 list [fake, real] -> 200; [fake] -> 403 kms-denied; restore -> 200"
  ensure_pod wallet "$DEMO_WALLET" || { fail 9 "pod wallet not Ready"; return; }
  policy_norm > "$STATE/release-key-policy.before-case9.json" || { fail 9 "cannot read live policy"; return; }
  echo "  saved pre-case-9 policy: .state/release-key-policy.before-case9.json; lists: $(policy_lists)"
  CASE9_DIRTY=1
  local a=0 b=0 i r
  echo "  (a) EXTRA_PCR4=<96 zeros> infra/50-kms.sh release-update"
  EXTRA_PCR4="$FAKE" "$ROOT/infra/50-kms.sh" release-update 2>&1 | sed 's/^/    /'
  echo "    live lists: $(policy_lists)"; echo "    sleep 60"; sleep 60
  r=$(ask wallet wallet); echo "  (a) ask wallet wallet -> $r"; blast
  [[ "$r" == "200 sha256=$WALLET_SHA "* ]] && a=1
  echo "  (b) ONLY_PCR4=<96 zeros> infra/50-kms.sh release-update"
  ONLY_PCR4="$FAKE" "$ROOT/infra/50-kms.sh" release-update 2>&1 | sed 's/^/    /'
  echo "    live lists: $(policy_lists)"; echo "    sleep 60"; sleep 60
  tset T9B_START "$(now)"
  for i in 1 2 3 4; do   # eventual consistency: allow up to 3 more tries 20 s apart
    r=$(ask wallet wallet); echo "  (b) try $i: ask wallet wallet -> $r"; blast
    [ "$(code_of "$r")" = 403 ] && break; sleep 20
  done
  [ "$(code_of "$r")" = 403 ] && [ "$(field_of "$r" reason)" = kms-denied ] && [ "$(field_of "$r" detail)" = AccessDeniedException ] && b=1
  if ! case9_restore; then
    echo "BLOCKED: release-key policy restore could not be verified - key may be left with PCR4=[fake]"
    fail 9 "BLOCKED: restore failed"; summary; exit 3
  fi
  if [ $a = 1 ] && [ $b = 1 ]; then pass 9 "[fake,real] -> 200; [fake] -> 403 kms-denied/AccessDeniedException; restored -> 200, policy == original"
  else fail 9 "a(200)=$a b(403 kms-denied)=$b; restore OK"; fi
}
case_6() {   # tamper PCR4 -> denied; reboot -> PCR4 back to reference -> allowed
  echo "== case 6: extend PCR4 on the TPM node, ask -> 403; reboot node; PCR4 = reference; ask -> 200"
  local inst node boot0 boot1 t_reboot tamper=0 rec=0 pcrok=0 out r i rd p4 p7 bp pa
  node=$(kubectl get node -l eks.amazonaws.com/nodegroup="$NODEGROUP" -o jsonpath='{.items[0].metadata.name}')
  inst=$(aws ec2 describe-instances --filters Name=tag:eks:nodegroup-name,Values="$NODEGROUP" Name=instance-state-name,Values=running \
           --query 'Reservations[].Instances[].[InstanceId,PrivateDnsName]' --output text)
  echo "  node $node; instance(s): $inst"
  [ "$(wc -l <<< "$inst" | tr -d ' ')" = 1 ] && [ "$(awk '{print $2}' <<< "$inst")" = "$node" ] || { fail 6 "instance/node mismatch"; return; }
  inst=$(awk '{print $1}' <<< "$inst")
  ensure_pod wallet "$DEMO_WALLET" || { fail 6 "pod wallet not Ready"; return; }
  echo "  tamper pod: tpm2_pcrextend -T device:/dev/tpmrm0 4:sha384=<96 zeros>"
  out=$(run_job_pod eksntpm-tamper "dnf install -y -q tpm2-tools >/dev/null && echo before: && tpm2_pcrread -T device:/dev/tpmrm0 sha384:4 \
        && tpm2_pcrextend -T device:/dev/tpmrm0 4:sha384=$FAKE && echo after: && tpm2_pcrread -T device:/dev/tpmrm0 sha384:4") \
    || echo "  tamper pod failed (PCR4 may or may not be extended) - rebooting anyway"
  echo "$out" | sed 's/^/    /'
  # from here on every failure still reaches the reboot below, so the node is never left tampered
  pa=$(pcr_of "$(sed -n '/^after:/,$p' <<< "$out")" 4)
  echo "  PCR4 after extend: ${pa:-<none>} (state $PCR4)"
  if [ -n "$pa" ] && [ "$pa" != "$(tr 'A-F' 'a-f' <<< "$PCR4")" ]; then
    tset T6_START "$(now)"
    expect_deny wallet wallet 403 kms-denied AccessDeniedException && tamper=1
    sleep 2; tset T6_END "$(now)"
  else echo "  PCR4 not changed by the extend - skipping the deny ask"; fi
  collect_broker_logs
  boot0=$(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.bootID}')
  t_reboot=$(now); echo "  reboot $inst at $t_reboot (bootID $boot0)"
  aws ec2 reboot-instances --instance-ids "$inst" || { fail 6 "reboot-instances failed"; return; }
  for i in $(seq 1 120); do   # up to 20 min
    boot1=$(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.bootID}' 2>/dev/null)
    rd=$(kubectl get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
    [ -n "$boot1" ] && [ "$boot1" != "$boot0" ] && [ "$rd" = True ] && break; sleep 10
  done
  echo "  node Ready=$rd bootID $boot1 at $(now)"
  [ "$boot1" != "$boot0" ] && [ "$rd" = True ] || { fail 6 "node did not come back Ready"; return; }
  bp=$(wait_broker "$t_reboot") || { kubectl -n "$BNS" get pod -o wide; fail 6 "broker not Ready after reboot"; return; }
  echo "  broker pod $bp Ready at $(now)"; kubectl -n "$BNS" get pod -o wide | sed 's/^/    /'
  out=$(run_job_pod eksntpm-pcr-check "dnf install -y -q tpm2-tools >/dev/null && tpm2_pcrread -T device:/dev/tpmrm0 sha384:4,7")
  echo "$out" | sed 's/^/    /'
  p4=$(pcr_of "$out" 4); p7=$(pcr_of "$out" 7)
  echo "  post-reboot PCR4=$p4 (state $PCR4)"; echo "  post-reboot PCR7=$p7 (state $PCR7)"
  [ "$p4" = "$PCR4" ] && [ "$p7" = "$PCR7" ] && pcrok=1
  new_pod wallet "$DEMO_WALLET" && expect_allow 6 wallet wallet "$WALLET_SHA" && rec=1
  case_1 1-post-reboot
  if [ $tamper = 1 ] && [ $pcrok = 1 ] && [ $rec = 1 ]; then
    pass 6 "after PCR4 extend 403 kms-denied/AccessDeniedException; after reboot PCR4/PCR7 = reference and 200"
  else fail 6 "tamper-deny=$tamper pcr-restored=$pcrok post-reboot-200=$rec"; fi
}
case_7() {   # CloudTrail evidence
  echo "== case 7: CloudTrail KMS Decrypt events for the release key since e2e start"
  # shellcheck disable=SC1090  # lp.env is chosen at run time
  [ -f "$TIMES" ] && . "$TIMES"
  local start="${E2E_START:-}" i ev ok_pcr d5 d6 d9 p4l
  [ -n "$start" ] || { fail 7 "no E2E_START in $TIMES"; return; }
  p4l=$(tr 'A-F' 'a-f' <<< "$PCR4")
  for i in $(seq 1 16); do   # poll up to 15 min
    ev=$(aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=Decrypt --start-time "$start" \
           --query 'Events[].CloudTrailEvent' --output json | jq -c --arg arn "$RELEASE_KEY_ARN" '.[] | fromjson
           | select(any(.resources[]?; .ARN == $arn) or .requestParameters.keyId == $arn
                    or ((.errorMessage // "") | contains($arn)))   # AccessDenied events carry no resources/keyId: key ARN only in errorMessage
           | {eventTime, errorCode, arn: .userIdentity.arn,
              pcr: ((.additionalEventData.recipient // {}) | with_entries(select(.key | test("pcr"; "i"))))}' | sort)
    ok_pcr=$(jq -s --arg p "$p4l" '[.[] | select(.errorCode == null) | .pcr | to_entries[]
             | select((.key | test("pcr4$"; "i")) and ((.value | ascii_downcase) == $p))] | length' <<< "$ev")
    d5=$(jq -s --arg a "${T5_START:-x}" --arg b "${T5_END:-x}" '[.[] | select((.errorCode // "") | test("AccessDenied"))
             | select(.eventTime >= $a and .eventTime <= $b)] | length' <<< "$ev")
    d6=$(jq -s --arg a "${T6_START:-x}" --arg b "${T6_END:-x}" '[.[] | select((.errorCode // "") | test("AccessDenied"))
             | select(.eventTime >= $a and .eventTime <= $b)] | length' <<< "$ev")
    echo "  poll $i $(now): events=$(grep -c . <<< "$ev") success-with-PCR4=ref:$ok_pcr denied(case5)=$d5 denied(case6)=$d6"
    [ "$ok_pcr" -ge 1 ] && [ "$d5" -ge 1 ] && [ "$d6" -ge 1 ] && break
    [ $i -lt 16 ] && sleep 60
  done
  echo "$ev" | sed 's/^/    /'
  if [ "$ok_pcr" -ge 1 ] && [ "$d5" -ge 1 ] && [ "$d6" -ge 1 ]; then
    pass 7 "$ok_pcr successful Decrypt(s) with recipient PCR4 = reference; AccessDenied in case-5 window: $d5, case-6 window: $d6"
  else fail 7 "success-with-PCR4=$ok_pcr denied5=$d5 denied6=$d6"; fi
}

summary() {
  echo "== summary"; printf '%s' "$RESULTS" | awk -F'|' 'NF {print "  CASE " $1 " " $2}'
  local s="$OUT/e2e-summary.md" exp line
  {
    echo "# e2e summary ($(now))"; echo
    echo "Full log: \`tests/out/$(basename "${E2E_LOG:-<stdout>}")\`; broker logs: \`tests/out/$(basename "$BLOG")\`"; echo
    echo "| case | expectation | result | evidence |"; echo "|---|---|---|---|"
    printf '%s' "$RESULTS" | while IFS='|' read -r c r d; do
      [ -n "$c" ] || continue
      case "$c" in
        1|1-*) exp="signed wallet image -> 200, sha256(body)=sha256(.state/wallet.txt)";;
        2) exp="unsigned image -> 403 unsigned";; 3) exp="other-key signature -> 403 bad-signature";;
        4) exp="web->wallet 403 kms-denied/InvalidCiphertextException; web->web 200";;
        5) exp="direct KMS Decrypt/ReEncrypt with broker role -> AccessDeniedException";;
        6) exp="PCR4 extended -> 403 kms-denied/AccessDeniedException; reboot -> PCR4 reference, 200";;
        7) exp="CloudTrail: success with recipient PCR4=ref; AccessDenied for case 5 and 6";;
        8) exp="10x broker+client restart -> 10x 200; no tpm-error";;
        9) exp="PCR4 [fake,real] 200; [fake] 403 kms-denied; restored";; *) exp="";;
      esac
      line=""; [ -n "${E2E_LOG:-}" ] && line=$(grep -n "^CASE $c $r" "$E2E_LOG" 2>/dev/null | tail -1 | cut -d: -f1)
      if [ -n "$line" ]; then line="$(basename "$E2E_LOG"):$line"; else line="CASE line"; fi
      echo "| $c | $exp | **$r** $d | $line |"
    done
  } > "$s.new"
  if [ -n "$PARTIAL" ] && [ -f "$s" ]; then   # partial re-run: keep the other cases' rows from the previous summary
    { sed -n '1,/^| case /p' "$s.new" | sed '/^| case /d' | sed "s|^Full log: |Re-run ($PARTIAL): |"
      grep -h '^Full log: \|^Re-run (\|^previous: ' "$s" | sed 's/^\(previous: \)*/previous: /'; echo
      sed -n '/^| case /,/^|---/p' "$s.new"
      awk -F' [|] ' -v keep=" $PARTIAL " 'FNR > 1 && /^[|] [^c-]/ { c = $1; sub(/^[|] /, "", c); if (index(keep, " " c " ") == 0 && index(keep, " " substr(c, 1, 1) " ") == 0) print }' "$s"
      sed '1,/^|---/d' "$s.new"; } > "$s.merged"
    mv "$s.merged" "$s"; rm -f "$s.new"
  else mv "$s.new" "$s"; fi
}
clog() { echo "$*" >&2; echo "$(now) [$$] $*" >> "$CLOG"; }   # stderr may be dead too; the file is the record
cleanup() {   # EXIT/INT/TERM; must survive a dead stdout (Ctrl-C kills `| tee`) and a second Ctrl-C
  trap '' PIPE INT TERM            # ignored dispositions are inherited by the children (aws, kubectl, 50-kms.sh)
  [ "$CLEANED" = 1 ] && return; CLEANED=1
  exec 1>>"$CLOG"                  # stdout may be a broken pipe: from here on, plain output goes to the log
  echo "--- cleanup [$$] (stdout -> this file)"   # also flushes bash's stale stdout buffer here, not into $(...)/stderr
  if [ "$CASE9_DIRTY" = 1 ]; then
    clog "!! exit during case 9: restoring release-key policy (details: tests/out/$(basename "$CLOG"))"
    if case9_restore 2>&1; then clog "case 9 restore OK"; else clog "BLOCKED: restore failed - release key may be left with PCR4=[fake]"; fi
  fi
  local ns p
  sort -u "$CREATED" 2>/dev/null | while read -r ns p; do
    [ -n "$p" ] && kubectl -n "$ns" delete pod "$p" --ignore-not-found --wait=false >/dev/null 2>&1 && clog "deleted pod $ns/$p"
  done
  rm -f "$CREATED"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

CASES="${*:-1 2 3 4 5 8 9 6 7}"; PARTIAL="${*:-}"
if [ $# -eq 0 ]; then : > "$TIMES"; : > "$BLOG"; tset E2E_START "$(now)"; fi
echo "# e2e start $(now)  cases: $CASES  node group $NODEGROUP  release key $RELEASE_KEY_ARN"
for c in $CASES; do "case_$c"; done
collect_broker_logs
if [ $# -eq 0 ]; then   # full run: remove test pods
  kubectl -n "$NS" delete pod --all --wait=false >/dev/null 2>&1
  kubectl -n "$BNS" delete pod eksntpm-attacker --ignore-not-found --wait=false >/dev/null 2>&1
fi
sort -u "$BLOG" -o "$BLOG"
summary
echo "# e2e end $(now)"
[ $FAILED = 0 ] || exit 1
