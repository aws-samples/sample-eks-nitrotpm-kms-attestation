#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # variables used by sourced files, remote scripts or kept for readability; unused loop counters
# c9: data-disk persistence on the LAB node (node group ${P2_NODEGROUP:-eksntpm-p2-tpm}, LAB image with SSM;
# the prod image has no SSM). Runs node-side probes via phase2/build/ssm-run.sh and REBOOTS the LAB instance.
# usage: bash phase2/tests/persist-lab.sh 2>&1 | tee phase2/out/persist-lab.txt
#   (i)   /mnt/data is on /dev/mapper/eksntpm-data (dm-crypt; table type only, the key is never printed), fs UUID,
#         /var/lib/containerd is bound from it
#   (ii)  write a marker /mnt/data/eksntpm-persist-marker (random content) + record its sha256; crictl images; PCR4
#   (iii) aws ec2 reboot-instances, wait for a new bootID + Ready (kubectl)
#   (iv)  marker absent, fs UUID changed, crypt mapping again, eksntpm-data-disk journal (entries after mount on the real
#         bind source), every containerd content blob newer than the boot time (store started empty), PCR4 == P2_LAB_PCR4
# Exit 0 PASS, 1 FAIL.
source "$(dirname "$0")/../../infra/lib.sh"
set +e
NG=${P2_NODEGROUP:-eksntpm-p2-tpm}; SSMRUN="$ROOT/phase2/build/ssm-run.sh"
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
# run a node-side script via SSM; print only its stdout (drop ssm-run's own status/header lines)
ssm() { SSM_TAIL_LINES=200 sh "$SSMRUN" "$IID" "$1" 8 > "$T/ssm.out" 2>&1; local rc=$?
  grep -vE '^(ssm-run: |---- (stdout|stderr) \(last)' "$T/ssm.out"; return $rc; }
lab_node() { kubectl get node -l eks.amazonaws.com/nodegroup="$NG" -o json |
  jq -r '[.items[] | select(.spec.unschedulable != true)
          | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))][0]
         | if . == null then "" else "\(.metadata.name) \(.spec.providerID | split("/") | last) \(.status.nodeInfo.bootID)" end'; }

read -r NODE IID BOOT <<< "$(lab_node)"
[ -n "$IID" ] || { echo "no Ready node in node group $NG"; exit 1; }
echo "== c9: data-disk persistence on LAB node $IID (${NODE%%.*}, ${P2_LAB_AMI:-?}, lab ref PCR4 ${P2_LAB_PCR4:0:8}...) via phase2/build/ssm-run.sh"

common='M=/mnt/data/eksntpm-persist-marker
B=/var/lib/containerd/io.containerd.content.v1.content/blobs/sha256
echo "-- findmnt /mnt/data"; findmnt -n -o TARGET,SOURCE,FSTYPE /mnt/data
echo "-- dmsetup table eksntpm-data (type only)"; dmsetup table eksntpm-data | awk "{print \$1, \$2, \$3}"
echo "-- fs UUID"; blkid -s UUID -o value /dev/mapper/eksntpm-data
'
pcr='echo "-- PCR4"; tpm2_pcrread sha384:4 | grep -E "^ +4 *:"; echo
'
crictl_images='echo "crictl images (count incl. header): $(crictl images 2>/dev/null | wc -l)"; crictl images 2>/dev/null
'
{ cat <<'EOF'
set -u
echo "host $(hostname) boot_id $(cat /proc/sys/kernel/random/boot_id) $(date -u +%FT%TZ)"
EOF
  echo "$common"
  cat <<'EOF'
echo "-- findmnt /var/lib/containerd"; findmnt -n -o TARGET,SOURCE /var/lib/containerd
echo "-- (ii) marker"
head -c 32 /dev/urandom | base64 > "$M" && sync
ls -l "$M"; echo "marker sha256 $(sha256sum "$M" | cut -d' ' -f1)"
EOF
  echo "$crictl_images$pcr"
} > "$T/before.sh"
{ cat <<'EOF'
set -u
bt=$(awk '/^btime/ {print $2}' /proc/stat)
echo "host $(hostname) boot_id $(cat /proc/sys/kernel/random/boot_id) btime $(date -u -d "@$bt" +%FT%TZ) now $(date -u +%FT%TZ)"
EOF
  echo "$common"
  cat <<'EOF'
echo "-- marker"; if [ -e "$M" ]; then echo "marker PRESENT sha256 $(sha256sum "$M" | cut -d' ' -f1)"; else echo "marker ABSENT"; fi
echo "-- eksntpm-data-disk journal (this boot)"
journalctl -b -u eksntpm-data-disk.service -o cat --no-pager | grep -E 'dmsetup table eksntpm-data|containerd root entries after mount'
find "$B" -type f -exec stat -c %Y {} + 2>/dev/null | awk -v bt="$bt" '{n++; if ($1 < bt) o++} END {printf "content blobs total: %d; older than boot: %d\n", n, o}'
EOF
  echo "$crictl_images$pcr"
} > "$T/after.sh"

echo "-- before reboot (i)+(ii)"
ssm "$T/before.sh" | sed '/^-- findmnt \/mnt\/data$/s/^-- /-- (i) /' | tee "$T/before.out"
grep -q '^marker sha256 ' "$T/before.out" || { echo "-- verdict"; echo "before-reboot probe failed -> FAIL"; exit 1; }

echo; echo "-- (iii)"
echo "reboot at $(now)"; aws ec2 reboot-instances --instance-ids "$IID" || { echo "reboot-instances failed -> FAIL"; exit 1; }
for _ in $(seq 1 60); do sleep 10
  read -r n2 iid2 boot2 <<< "$(lab_node)"; [ "$iid2" = "$IID" ] && [ -n "$boot2" ] && [ "$boot2" != "$BOOT" ] && break; done
[ "$iid2" = "$IID" ] && [ "$boot2" != "$BOOT" ] || { echo "node did not come back Ready with a new bootID -> FAIL"; exit 1; }
echo "after: bootID=$boot2 Ready=True at $(now)"
sleep 10   # let SSM agent / image pulls settle

echo "-- (iv) after reboot"
ssm "$T/after.sh" | tee "$T/after.out"

# ---- verdict
val() { grep -A1 -- "^-- $2\$" "$1" | tail -1 | tr -d '\r'; }
msha=$(sed -n 's/^marker sha256 //p' "$T/before.out"); mafter=$(grep -E '^marker (ABSENT|PRESENT)' "$T/after.out")
u0=$(val "$T/before.out" "fs UUID"); u1=$(val "$T/after.out" "fs UUID")
t0=$(val "$T/before.out" "dmsetup table eksntpm-data (type only)"); t1=$(val "$T/after.out" "dmsetup table eksntpm-data (type only)")
m1=$(val "$T/after.out" "findmnt /mnt/data")
ent=$(sed -n 's/.*containerd root entries after mount: \([0-9]*\) (bind source \/mnt\/data\/var_lib_containerd,.*/\1/p' "$T/after.out" | head -1)
read -r tot old <<< "$(sed -n 's/^content blobs total: \([0-9]*\); older than boot: \([0-9]*\)$/\1 \2/p' "$T/after.out")"
i0=$(sed -n 's/^crictl images (count incl. header): //p' "$T/before.out"); i1=$(sed -n 's/^crictl images (count incl. header): //p' "$T/after.out")
p0=$(grep -oE '0x[0-9A-Fa-f]{96}' "$T/before.out" | head -1 | cut -c3- | tr A-F a-f)
p1=$(grep -oE '0x[0-9A-Fa-f]{96}' "$T/after.out" | head -1 | cut -c3- | tr A-F a-f)
echo "-- verdict"
v="marker ${mafter#marker } (was sha256 ${msha:0:8}...); fs UUID ${u0:0:8}... -> ${u1:0:8}... (new fs, new crypt mapping $t1); containerd root entries after mount ${ent:-?} on the real bind source; ${old:-?}/${tot:-?} content blobs older than boot (images incl. header: $i0 before, $i1 after); PCR4 ${p1:0:8}... (before ${p0:0:8}..., P2_LAB_PCR4 ${P2_LAB_PCR4:0:8}...)"
if [ "$mafter" = "marker ABSENT" ] && [ -n "$u0" ] && [ -n "$u1" ] && [ "$u0" != "$u1" ] && \
   [[ "$t0" =~ ^0\ [0-9]+\ crypt$ ]] && [[ "$t1" =~ ^0\ [0-9]+\ crypt$ ]] && [ "$m1" = "/mnt/data /dev/mapper/eksntpm-data xfs" ] && \
   [ "$ent" = 0 ] && [ -n "$tot" ] && [ "$tot" -gt 0 ] && [ "$old" = 0 ] && \
   [ -n "$p1" ] && [ "$p1" = "$p0" ] && [ "$p1" = "$(tr A-F a-f <<< "${P2_LAB_PCR4:-}")" ]; then
  echo "$v -> PASS"; exit 0
fi
echo "$v -> FAIL"; exit 1
