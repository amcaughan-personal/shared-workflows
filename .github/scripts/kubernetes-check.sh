#!/usr/bin/env bash
# Validates a directory of Kubernetes manifests with kubeconform: every plain manifest, every
# kustomization rendered with kubectl kustomize, and every Helm chart rendered with helm
# template. A chart is rendered once with each values file in its ci/ folder (Helm's convention
# for test values, e.g. for required values), or once with its defaults if it has none. Chart
# files (Chart.yaml, values.yaml, templates/, ci/) and kustomization.yaml files themselves
# aren't manifests, and nor is a YAML file with neither a top-level apiVersion nor a kind (e.g. a
# settings file); those are listed as skipped. A file with only one of the two is still checked,
# and fails.
#   kubernetes-check.sh <dir> <CRDs-catalog commit> [kubernetes version]
#
# Custom resources (e.g. Argo CD Applications, Karpenter NodePools) are checked against the
# community CRDs-catalog (github.com/datreeio/CRDs-catalog) at a pinned commit. -strict
# fails on fields a schema doesn't define, so typos are caught.
set -euo pipefail
dir="$1"; catalog_commit="$2"; k8s_version="${3:-master}"
rendered="$(mktemp -d)"

manifests=()
while IFS= read -r f; do
  if grep -qE '^(apiVersion|kind):' "$f"; then
    manifests+=("$f")
  else
    echo "skipped $f: not a Kubernetes manifest"
  fi
done < <(find "$dir" \( -name '*.yaml' -o -name '*.yml' \) -not -path '*/templates/*' \
  -not -path '*/ci/*' -not -path '*/charts/*' -not -name 'Chart.yaml' -not -name 'values.yaml' \
  -not -name 'kustomization.yaml' | sort)
while IFS= read -r k; do
  out="$rendered/$(printf '%s' "$k" | tr '/' '_').yaml"
  kubectl kustomize "$k" > "$out"
  echo "rendered $k"
done < <(find "$dir" -name kustomization.yaml -exec dirname {} \; | sort)

while IFS= read -r chart; do
  # helm dependency build only fetches from repos it knows: add each http(s) repo the chart
  # depends on (Chart.yaml's `repository:` lines).
  while IFS= read -r repo; do
    helm repo add "$(printf '%s' "$repo" | md5sum | cut -c1-12)" "$repo" --force-update > /dev/null
  done < <(sed -n 's/^ *repository: *"\{0,1\}\(https\{0,1\}:[^"]*\)"\{0,1\} *$/\1/p' "$chart/Chart.yaml")
  # Chart downloads (often GitHub release files) fail now and then: three tries.
  for attempt in 1 2 3; do
    helm dependency build "$chart" > /dev/null && break
    if (( attempt == 3 )); then exit 1; fi
    echo "dependency download for $chart failed; retrying in $((attempt * 10))s"
    sleep $((attempt * 10))
  done
  mapfile -t values < <(find "$chart/ci" -name '*.yaml' 2>/dev/null | sort)
  if (( ${#values[@]} == 0 )); then values=(""); fi
  for v in "${values[@]}"; do
    out="$rendered/$(printf '%s' "$chart${v:+-$(basename "$v" .yaml)}" | tr '/' '_').yaml"
    helm template ci "$chart" ${v:+--values "$v"} > "$out"
    echo "rendered $chart${v:+ with $v}"
  done
done < <(find "$dir" -name Chart.yaml -not -path '*/charts/*' -exec dirname {} \; | sort)

# CustomResourceDefinitions come from upstream charts (e.g. Argo CD's) and kubeconform has no
# schema for the kind itself; the custom resources they define are still checked.
kubeconform -strict -summary -output text -kubernetes-version "$k8s_version" \
  -skip CustomResourceDefinition \
  -schema-location default \
  -schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/${catalog_commit}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
  "${manifests[@]}" "$rendered"/*.yaml
