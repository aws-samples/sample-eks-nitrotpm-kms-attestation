#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Runs LOCALLY: build the EKS attestable image on the builder.
#   bash phase2/build/40-build-eks.sh [profile=lab|prod] [variant-name]
# 1. stages phase2/kiwi/eks + eks-files.list + the key-broker files, tars and ships them (base64) via SSM
# 2. on the builder (nohup): ensure the EKS source volume is mounted read-only at /mnt/eks, copy the listed files into
#    the description's root/, kiwi-ng --profile <profile> system build into /root/p2/eks-<variant>
# Poll: /root/p2/eks-<variant>/../eks-<variant>.log ; done marker /root/p2/eks-<variant>.done (rc);
# summary /root/p2/eks-<variant>.txt (versions, timing, sha256, pcr_measurements.json).
# Prerequisite: the source volume (Name=$PREFIX-p2-eks-src, from COPY_AMI_ID's root snapshot) is attached to the builder:
#   bash phase2/build/35-source-volume.sh
# Build id (baked as git=<id> into /etc/eks/eksntpm-source-ami) and SOURCE_DATE_EPOCH:
#   inside a git work tree: <short git sha>[-dirty] and the HEAD commit time (unchanged)
#   outside (e.g. an unpacked archive, no .git): nogit-<first 8 hex of sha256 over the build inputs
#   (phase2/kiwi/eks, phase2/kiwi/eks-files.list, broker/keybroker, broker/tpm-scrub.sh; sorted "<sha256>  <path>" list)>,
#   the uncommitted-changes check is skipped, SOURCE_DATE_EPOCH = $SOURCE_DATE_EPOCH if set, else the newest input mtime
#   (BUILD_ID_ONLY=1: print the build id and exit, without touching AWS / the builder)
source "$(dirname "$0")/../../infra/lib.sh"
sha256_of() { (sha256sum "$@" 2>/dev/null || shasum -a 256 "$@") | awk '{print $1}'; }
build_inputs() {
  (cd "$ROOT" && find phase2/kiwi/eks phase2/kiwi/eks-files.list broker/keybroker broker/tpm-scrub.sh -type f \
     ! -name .DS_Store ! -name '*.pyc' ! -path '*/__pycache__/*' ! -path '*/.pytest_cache/*' | LC_ALL=C sort)
}
build_inputs_hash() {
  (cd "$ROOT" && build_inputs | while IFS= read -r f; do printf '%s  %s\n' "$(sha256_of "$f")" "$f"; done) \
    | sha256_of - | cut -c1-8
}
in_git() { git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; }
build_id() {
  if in_git; then
    echo "$(cd "$ROOT" && git rev-parse --short HEAD)$(cd "$ROOT" && git diff --quiet HEAD -- phase2/kiwi broker/keybroker broker/tpm-scrub.sh broker/cosign.pub || echo -dirty)"
  else
    log "not a git work tree: skipping the uncommitted-changes check; build id from a sha256 over the build inputs"
    echo "nogit-$(build_inputs_hash)"
  fi
}
build_epoch() {
  if in_git; then (cd "$ROOT" && git log -1 --format=%ct)
  elif [ -n "${SOURCE_DATE_EPOCH:-}" ]; then echo "$SOURCE_DATE_EPOCH"
  else (cd "$ROOT" && build_inputs | while IFS= read -r f; do stat -c %Y "$f" 2>/dev/null || stat -f %m "$f"; done) \
         | sort -n | tail -1
  fi
}
if [ "${BUILD_ID_ONLY:-}" = 1 ]; then
  ID=$(build_id); E=$(build_epoch); log "SOURCE_DATE_EPOCH=$E"; echo "$ID"; exit 0
fi
SS=${SS:-$ROOT/phase2/build/ssm-run.sh}   # override with SS=<other helper> (same args)
PROFILE=${1:-lab}; VAR=${2:-$PROFILE}
SRC_VOL=$(aws ec2 describe-volumes --filters Name=tag:Name,Values=$PREFIX-p2-eks-src Name=tag:Project,Values=$PREFIX \
  Name=attachment.instance-id,Values="$P2_BUILDER_ID" --query 'Volumes[0].VolumeId' --output text)
[ "$SRC_VOL" != None ] || die "source volume $PREFIX-p2-eks-src not attached to $P2_BUILDER_ID (run phase2/build/35-source-volume.sh)"
SRC_AMI_NAME=$(aws ec2 describe-images --image-ids "$COPY_AMI_ID" --query 'Images[0].Name' --output text)
# stage the description + the key-broker: broker/keybroker (as is, no tests / caches) -> root/opt/key-broker/,
# broker/tpm-scrub.sh -> root/opt/key-broker/, broker/cosign.pub (phase-1 sign-key public key) -> root/etc/key-broker/,
# eksntpm-key-broker.service.in rendered with account/region. crictl is read from your own ECR repository on the builder (sha256-checked).
STG=$(mktemp -d); trap 'rm -rf "$STG"' EXIT
cp -R "$ROOT/phase2/kiwi/eks" "$ROOT/phase2/kiwi/eks-files.list" "$STG/"
R="$STG/eks/root"; mkdir -p "$R/opt/key-broker" "$R/etc/key-broker" "$R/usr/local/bin"
cp -R "$ROOT/broker/keybroker" "$R/opt/key-broker/"; find "$R/opt/key-broker" -name __pycache__ -prune -exec rm -rf {} +
cp "$ROOT/broker/tpm-scrub.sh" "$R/opt/key-broker/"; cp "$ROOT/broker/cosign.pub" "$R/etc/key-broker/cosign.pub"
sed -e "s|__ACCOUNT__|$ACCOUNT|g" -e "s|__REGION__|$REGION|g" "$R/etc/systemd/system/eksntpm-key-broker.service.in" \
  > "$R/etc/systemd/system/eksntpm-key-broker.service"; rm "$R/etc/systemd/system/eksntpm-key-broker.service.in"
# broker config rendered from $PREFIX (the git copy has __PREFIX__ placeholders)
sed -e "s|__PREFIX__|$PREFIX|g" "$ROOT/phase2/kiwi/eks/root/etc/key-broker/config.json" > "$R/etc/key-broker/config.json"
jq -e --arg p "$PREFIX" '.secret_prefix == "\($p)/p2-" and (tostring | test("__[A-Z]+__") | not)' "$R/etc/key-broker/config.json" \
  >/dev/null || die "rendered config.json is wrong: $(cat "$R/etc/key-broker/config.json")"
# NodeConfig generated into the staged tree (the git copy is a placeholder); die unless cluster + endpoint match
NC="$R/etc/eks/nodeadm.d/10-eksntpm-p2.yaml"
bash "$ROOT/phase2/build/40-nodeconfig.sh" "$NC" || die "40-nodeconfig.sh failed"
EP=$(aws eks describe-cluster --name "$CLUSTER" --query cluster.endpoint --output text)
[ "$(awk '$1=="name:"{print $2; exit}' "$NC")" = "$CLUSTER" ] || die "NodeConfig cluster name != $CLUSTER"
[ -n "$EP" ] && [ "$(awk '$1=="apiServerEndpoint:"{print $2; exit}' "$NC")" = "$EP" ] || die "NodeConfig endpoint != describe-cluster endpoint ($EP)"
! grep -q '__[A-Z]*__' "$NC" "$R/etc/key-broker/config.json" || die "placeholder left in NodeConfig/config.json"
log "NodeConfig: cluster $CLUSTER endpoint $EP (checked)"
# fixed mtimes (= HEAD commit time) so the same commit gives the same file metadata in the image (reproducibility)
# (portable: GNU `date -d @E` or BSD `date -r E`; local time zone is used by both date and touch -t)
EPOCH=$(build_epoch)
[ -n "$EPOCH" ] || die "cannot determine SOURCE_DATE_EPOCH"
TS=$(date -d "@$EPOCH" +%Y%m%d%H%M.%S 2>/dev/null || date -r "$EPOCH" +%Y%m%d%H%M.%S) || die "cannot format SOURCE_DATE_EPOCH"
find "$STG" -exec touch -h -t "$TS" {} +
# builder toolchain: installed here if missing, pinned to fixed versions
# (e2fsprogs: AL2023 base package, version not recorded). Idempotent: dnf runs only when rpm -q fails.
P2_TOOLS="kiwi-cli-10.3.0-1.amzn2023 veritysetup-2.6.1-1.amzn2023.0.1 erofs-utils-1.8.6-1.amzn2023.0.1 aws-nitro-tpm-tools-1.1.2-1.amzn2023 dosfstools-4.2-1.amzn2023.0.2 xfsprogs-6.12.0-3.amzn2023.0.1 e2fsprogs"
CRICTL_SHA=$(cut -d' ' -f1 "$ROOT/broker/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz.sha256")
# (older GNU tar, e.g. Amazon Linux 2, may not know --no-xattrs: fall back to plain tar)
TGZ=$(cd "$STG" && { COPYFILE_DISABLE=1 tar --no-xattrs -czf - eks eks-files.list 2>/dev/null || tar -czf - eks eks-files.list; } | base64 | tr -d '\n')
[ -n "$TGZ" ] || die "staging tarball empty"
GIT=$(build_id)
T=$(mktemp)
cat > "$T" <<EOS
set -u
W=/root/p2; V=$VAR; P=$PROFILE; SERIAL=\$(echo $SRC_VOL | tr -d -)
mkdir -p \$W && cd \$W && rm -rf \$W/desc-\$V && mkdir -p \$W/desc-\$V
echo $TGZ | base64 -d | tar xzf - -C \$W/desc-\$V
cat > \$W/build-eks.sh <<'EOB'
#!/bin/bash
set -u
W=/root/p2; V=\$1; P=\$2; SERIAL=\$3; SRC_AMI_NAME=\$4; GIT=\$5
D=\$W/desc-\$V/eks; L=\$W/desc-\$V/eks-files.list; OUT=\$W/eks-\$V
exec > \$W/eks-\$V.log 2>&1
rm -f \$W/eks-\$V.done
T0=\$(date +%s)
rpm -q $P2_TOOLS >/dev/null 2>&1 || dnf install -y $P2_TOOLS
rpm -q $P2_TOOLS || { echo "builder toolchain is not at the pinned versions"; echo 1 > \$W/eks-\$V.done; exit 1; }
DEV=\$(lsblk -dnpo NAME,SERIAL | awk -v s=\$SERIAL '\$2==s{print \$1}')
[ -n "\$DEV" ] || { echo "source volume \$SERIAL not found"; echo 1 > \$W/eks-\$V.done; exit 1; }
if ! mountpoint -q /mnt/eks; then mkdir -p /mnt/eks; mount -o ro,nouuid,norecovery \${DEV}p1 /mnt/eks || { echo 1 > \$W/eks-\$V.done; exit 1; }; fi
findmnt /mnt/eks
grep -q 'standard-1.34' /mnt/eks/etc/eks/release 2>/dev/null || cat /mnt/eks/etc/eks/release
# copy listed files (keep mode/owner/symlinks); our root/ files win (they are not in the list)
grep -v '^#' \$L | grep -v '^\$' | while read -r f; do
  case "\$f" in */) mkdir -p "\$D/root\$f"; continue;; esac
  [ -e "/mnt/eks\$f" ] || { echo "MISSING \$f"; exit 1; }
  mkdir -p "\$D/root\$(dirname "\$f")"; cp -a "/mnt/eks\$f" "\$D/root\$f"
done || { echo "copy failed"; echo 1 > \$W/eks-\$V.done; exit 1; }
# crictl (key-broker dependency, not on the EKS AMI): NO internet download. The tarball is an OCI artifact in your own
# ECR repo (tag vendor-crictl-$CRICTL_VERSION, pushed by lp/10-deploy.sh step vendor from the manually downloaded lp/vendor file).
# Read it with the builder role (ecr:BatchGetImage + GetDownloadUrlForLayer on $PREFIX-demo), check that the single layer digest ==
# sha256:$CRICTL_SHA (broker/vendor/*.sha256), fetch it from the presigned layer URL (S3), then check the sha256 of the file.
CT=\$W/crictl-$CRICTL_VERSION-linux-amd64.tar.gz
if ! { [ -f \$CT ] && echo "$CRICTL_SHA  \$CT" | sha256sum -c --quiet; }; then   # file already present with the right sha256: no download
  CMF=\$(aws ecr batch-get-image --region $REGION --repository-name $PREFIX-demo --image-ids imageTag=vendor-crictl-$CRICTL_VERSION \
          --accepted-media-types application/vnd.oci.image.manifest.v1+json --query 'images[0].imageManifest' --output text)
  CLAYER=\$(printf '%s' "\$CMF" | python3 -c 'import json,sys; l=json.load(sys.stdin)["layers"]; print(l[0]["digest"] if len(l)==1 else "")')
  [ "\$CLAYER" = "sha256:$CRICTL_SHA" ] || { echo "ECR $PREFIX-demo:vendor-crictl-$CRICTL_VERSION layer is '\$CLAYER', expected sha256:$CRICTL_SHA (run lp/10-deploy.sh --only vendor)"; echo 1 > \$W/eks-\$V.done; exit 1; }
  CURL=\$(aws ecr get-download-url-for-layer --region $REGION --repository-name $PREFIX-demo --layer-digest sha256:$CRICTL_SHA --query downloadUrl --output text)
  curl -fsSL -o \$CT "\$CURL" || { echo "crictl layer download from ECR failed"; echo 1 > \$W/eks-\$V.done; exit 1; }
fi
echo "$CRICTL_SHA  \$CT" | sha256sum -c || { echo "crictl sha256 mismatch"; echo 1 > \$W/eks-\$V.done; exit 1; }
tar -xzf \$CT -C \$D/root/usr/local/bin crictl && chmod 0755 \$D/root/usr/local/bin/crictl
echo "SRC_AMI_NAME=\$SRC_AMI_NAME" > \$D/root/etc/eks/eksntpm-source-ami
# no variant name in the image (identical descriptions must give identical images; variant goes to the summary only)
echo "git=\$GIT profile=\$P" >> \$D/root/etc/eks/eksntpm-source-ami
# provenance: baked public key + broker code tree hash (same method as eksntpm-evidence prints at boot)
echo "cosign_pub_sha256=\$(sha256sum \$D/root/etc/key-broker/cosign.pub | cut -d' ' -f1)" >> \$D/root/etc/eks/eksntpm-source-ami
echo "broker_tree_sha256=\$(cd \$D/root/opt/key-broker && find . -type f | LC_ALL=C sort | xargs sha256sum | sha256sum | cut -d' ' -f1)" >> \$D/root/etc/eks/eksntpm-source-ami
touch -h -d @$EPOCH \$D/root/etc/eks/eksntpm-source-ami \$D/root/usr/local/bin/crictl
( cd \$D/root && find . -type f | sort | xargs sha256sum ) > \$W/eks-\$V.rootfiles.sha256
T1=\$(date +%s)
rm -rf \$OUT
# reproducibility (reproducibility): KIWI seeds fs UUIDs / mbrid from it, mkfs.erofs clamps mtimes to it
export SOURCE_DATE_EPOCH=$EPOCH
kiwi-ng --loglevel 10 --profile \$P system build --description \$D --target-dir \$OUT
RC=\$?
T2=\$(date +%s)
echo "KIWI_RC=\$RC"
{
  echo "== EKS image build variant=\$V profile=\$P git=\$GIT (\$(date -u +%FT%TZ))"
  echo "source AMI: \$SRC_AMI_NAME"; cat /mnt/eks/etc/eks/release
  echo "== builder toolchain (rpm)"; rpm -q $P2_TOOLS python3-kiwi
  echo "== /etc/eks/eksntpm-source-ami (baked)"; cat \$D/root/etc/eks/eksntpm-source-ami
  echo "== timing (s): copy=\$((T1-T0)) kiwi=\$((T2-T1)) KIWI_RC=\$RC"
  echo "== outputs"; ls -la \$OUT
  echo "== raw sha256"; sha256sum \$OUT/*.raw
  echo "== image rpms (selected)"; grep -E '^(kernel6.12|containerd|runc|nerdctl|soci-snapshotter|amazon-ssm-agent|iptables-nft|tpm2-tools|systemd|aws-nitro-tpm-tools)\|' \$OUT/*.packages
  echo "== image root files sha256 (overlay root/)"; cat \$W/eks-\$V.rootfiles.sha256
  echo "== pcr_measurements.json"; cat \$OUT/pcr_measurements.json
} > \$W/eks-\$V.txt 2>&1
echo \$RC > \$W/eks-\$V.done
EOB
nohup bash \$W/build-eks.sh \$V \$P \$SERIAL "$SRC_AMI_NAME" "$GIT" >/dev/null 2>&1 &
echo "started build variant=\$V profile=\$P pid \$! log \$W/eks-\$V.log"
EOS
sh "$SS" "$P2_BUILDER_ID" "$T" 2; rm -f "$T"
