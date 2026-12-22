#!/usr/bin/env bash
# Makes sure this commit has an image in ECR: builds it if what goes into it changed since the
# previous commit, otherwise tags the previous commit's image again. Run by push-image.yml from
# the root of the calling repo.
#
# Environment: IMAGE (its folder and name), IMAGE_PATHS (paths, space-separated), REGISTRY, BEFORE
# (the previous commit; may be empty), GITHUB_REPOSITORY, GITHUB_SHA, GITHUB_STEP_SUMMARY.
set -euo pipefail

repository="${GITHUB_REPOSITORY#*/}-$IMAGE"

has_tag() {
  local count
  # A failed call stops the run; it doesn't say whether the tag exists.
  count="$(aws ecr batch-get-image --repository-name "$repository" --image-ids imageTag="$1" \
    --query 'length(images)' --output text)" || exit 1
  [ "$count" != "0" ]
}

if has_tag "$GITHUB_SHA"; then
  echo "$repository:$GITHUB_SHA is already pushed."
  exit 0
fi

# shellcheck disable=SC2086 # IMAGE_PATHS is a list of paths
if [ -n "${BEFORE:-}" ] && git cat-file -e "$BEFORE^{commit}" 2>/dev/null \
  && git diff --quiet "$BEFORE" "$GITHUB_SHA" -- $IMAGE_PATHS && has_tag "$BEFORE"; then
  # The index's own manifest and media type, so the new tag points at the same index.
  index="$(aws ecr batch-get-image --repository-name "$repository" --image-ids imageTag="$BEFORE" \
    --accepted-media-types application/vnd.oci.image.index.v1+json \
      application/vnd.docker.distribution.manifest.list.v2+json \
      application/vnd.oci.image.manifest.v1+json \
      application/vnd.docker.distribution.manifest.v2+json \
    --query 'images[0]' --output json)"
  aws ecr put-image --repository-name "$repository" --image-tag "$GITHUB_SHA" \
    --image-manifest "$(jq -r .imageManifest <<< "$index")" \
    --image-manifest-media-type "$(jq -r .imageManifestMediaType <<< "$index")" > /dev/null
  echo "Tagged $repository:$BEFORE as $GITHUB_SHA (inputs unchanged)" >> "$GITHUB_STEP_SUMMARY"
  exit 0
fi

# One index plus an image per platform. No provenance or SBOM attestations, which would add more
# manifests to the registry.
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY"
docker buildx build --quiet --push --platform linux/amd64,linux/arm64 \
  --provenance=false --sbom=false --file "$IMAGE/Dockerfile" --tag "$REGISTRY/$repository:$GITHUB_SHA" .
echo "Built and pushed $repository:$GITHUB_SHA (linux/amd64, linux/arm64)" >> "$GITHUB_STEP_SUMMARY"
