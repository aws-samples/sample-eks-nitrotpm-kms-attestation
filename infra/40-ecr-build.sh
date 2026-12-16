#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# ECR repos + build/push of the broker image and the four demo variants (single-arch linux/amd64 manifests).
# usage: infra/40-ecr-build.sh [broker|demo|all]   (default all)
# Idempotent: existing repos are reused; image tags are IMMUTABLE (except sha256-*.sig), so an existing tag is not rebuilt (its digest is reused).
#   broker tag = <short git sha>-<first 8 hex of sha256(broker/cosign.pub)>  (cosign.pub is gitignored)
#   outside a git work tree (e.g. an unpacked archive): nogit-<first 8 hex of sha256 over broker/ file contents>-<same>
#   (BROKER_TAG_ONLY=1: print the tag and exit, without touching AWS / docker)
source "$(dirname "$0")/lib.sh"
WHAT="${1:-all}"
REG="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"
VARIANTS="wallet web unsigned otherkey"

# Tags are immutable except cosign's signature tags (sha256-<hex>.sig), which cosign rewrites when it adds a
# second signature / re-signs after key rotation (docs/design.md, section "CI side").
MUT=IMMUTABLE_WITH_EXCLUSION; MUT_EXCL='filterType=WILDCARD,filter=sha256-*.sig'
ensure_repo() {
  local cur
  if cur=$(aws ecr describe-repositories --repository-names "$1" \
             --query 'repositories[0].[imageTagMutability,join(`,`,imageTagMutabilityExclusionFilters[].filter || `[]`)]' \
             --output text 2>/dev/null); then
    log "repo $1 exists ($cur)"
    if [ "$cur" != "$MUT	sha256-*.sig" ]; then
      local arn proj; arn=$(aws ecr describe-repositories --repository-names "$1" --query 'repositories[0].repositoryArn' --output text)
      proj=$(aws ecr list-tags-for-resource --resource-arn "$arn" --query "tags[?Key=='Project'].Value | [0]" --output text)
      [ "$proj" = "$PREFIX" ] || die "repo $1 is not tagged Project=$PREFIX; not changing its tag mutability"
      aws ecr put-image-tag-mutability --repository-name "$1" --image-tag-mutability "$MUT" \
        --image-tag-mutability-exclusion-filters "$MUT_EXCL" >/dev/null
      log "repo $1: tag mutability set to $MUT ($MUT_EXCL)"
    fi
  else aws ecr create-repository --repository-name "$1" --image-tag-mutability "$MUT" \
         --image-tag-mutability-exclusion-filters "$MUT_EXCL" \
         --tags "Key=Project,Value=$PREFIX" --query repository.repositoryUri --output text; log "created repo $1"; fi
}
# prints the digest of REPO:TAG in ECR, or nothing
ecr_digest() {
  aws ecr describe-images --repository-name "$1" --image-ids "imageTag=$2" \
    --query 'imageDetails[0].imageDigest' --output text 2>/dev/null || true
}
# build+push CONTEXT as REPO:TAG (extra buildx args after the 3rd), print repo@digest
build_push() {
  local repo="$1" tag="$2" ctx="$3"; shift 3
  local d; d=$(ecr_digest "$repo" "$tag")
  if [[ "$d" == sha256:* ]]; then
    log "$repo:$tag already in ECR ($d), not rebuilding"
  else
    local t0=$SECONDS
    log "building+pushing $REG/$repo:$tag"
    docker buildx build --platform linux/amd64 --provenance=false --sbom=false --push \
      -t "$REG/$repo:$tag" "$@" "$ctx" >&2
    log "pushed $repo:$tag in $((SECONDS-t0))s"
    d=$(docker buildx imagetools inspect "$REG/$repo:$tag" --format '{{json .Manifest.Digest}}' | tr -d '"')
  fi
  [[ "$d" == sha256:* ]] || die "no digest for $repo:$tag"
  local mt; mt=$(docker buildx imagetools inspect --raw "$REG/$repo@$d" | jq -r .mediaType)
  case "$mt" in
    application/vnd.docker.distribution.manifest.v2+json|application/vnd.oci.image.manifest.v1+json) ;;
    *) die "$repo@$d is not a single image manifest (mediaType=$mt)" ;;
  esac
  log "$repo:$tag -> $d ($mt)"
  echo "$REG/$repo@$d"
}

sha256_of() { (sha256sum "$@" 2>/dev/null || shasum -a 256 "$@") | awk '{print $1}'; }
# hash over the broker/ build context as git would ship it (gitignored files excluded): "<sha256>  <path>" per file
broker_tree_hash() {
  (cd "$ROOT" && find broker -type f ! -path 'broker/vendor/*' ! -name cosign.pub ! -name .DS_Store ! -name '*.pyc' \
       ! -path '*/__pycache__/*' ! -path '*/.pytest_cache/*' | LC_ALL=C sort | while IFS= read -r f; do
     printf '%s  %s\n' "$(sha256_of "$f")" "$f"; done) | sha256_of - | cut -c1-8
}
broker_tag() {
  [ -f "$ROOT/broker/cosign.pub" ] || die "broker/cosign.pub missing; run infra/50-kms.sh sign first"
  local pub8; pub8=$(sha256_of "$ROOT/broker/cosign.pub" | cut -c1-8)
  if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    [ -z "$(git -C "$ROOT" status --porcelain -- broker | grep -v '\.DS_Store$')" ] \
      || die "broker/ has uncommitted changes; commit first (the tag is the git sha)"
    echo "$(git -C "$ROOT" rev-parse --short HEAD)-$pub8"
  else
    log "not a git work tree: skipping the uncommitted-changes check; tag from a sha256 over broker/ file contents"
    echo "nogit-$(broker_tree_hash)-$pub8"
  fi
}
if [ "${BROKER_TAG_ONLY:-}" = 1 ]; then broker_tag; exit 0; fi

ensure_repo "$PREFIX-broker"; ensure_repo "$PREFIX-demo"
aws ecr get-login-password | docker login --username AWS --password-stdin "$REG" >/dev/null
state_set DEMO_REPO "$REG/$PREFIX-demo"

if [ "$WHAT" = all ] || [ "$WHAT" = broker ]; then
  [ -f "$ROOT/broker/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz" ] || die "run infra/fetch-vendor.sh first"
  TAG=$(broker_tag)
  ref=$(build_push "$PREFIX-broker" "$TAG" "$ROOT/broker" --build-arg "CRICTL_VERSION=$CRICTL_VERSION")
  state_set BROKER_IMAGE "$ref"; echo "BROKER_IMAGE=$ref (tag $TAG)"
fi

if [ "$WHAT" = all ] || [ "$WHAT" = demo ]; then
  seen=""
  for v in $VARIANTS; do
    ref=$(build_push "$PREFIX-demo" "$v" "$ROOT/demo" --build-arg "VARIANT=$v")
    case " $seen " in *" ${ref#*@} "*) die "DEMO_$v digest ${ref#*@} duplicates another variant";; esac
    seen="$seen ${ref#*@}"
    V=$(tr '[:lower:]' '[:upper:]' <<<"$v"); state_set "DEMO_$V" "$ref"; echo "DEMO_$V=$ref"
  done
fi
