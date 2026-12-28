#!/bin/bash
# spec.storage.persistence.enabled=false, and a changed size, on main
set -euo pipefail
k() { kubectl -n agents "$@"; }
kubectl create ns agents >/dev/null
inst() { printf -- '---\napiVersion: hermes.agent/v1\nkind: HermesInstance\nmetadata: {name: %s, namespace: agents}\nspec: %s\n' "$1" "$2"; }
{ inst nodisk '{image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}, storage: {persistence: {enabled: false}}}'; inst disk '{image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}, storage: {persistence: {enabled: true, size: 1Gi}}}'; } > /tmp/i.yaml
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/i.yaml > /tmp/o 2>&1 && break; sleep 2; done; cat /tmp/o
for n in $(seq 60); do k get sts nodisk disk >/dev/null 2>&1 && break; sleep 2; done; k rollout status sts/nodisk --timeout=6m | tail -1; k rollout status sts/disk --timeout=6m | tail -1
echo "== persistence.enabled=false"; echo "  stored: $(k get hi nodisk -o jsonpath='{.spec.storage.persistence}')"
k get pvc nodisk-data -o json | jq -r '"  PVC \(.metadata.name): \(.status.phase), \(.spec.resources.requests.storage), owner \(.metadata.ownerReferences[0].kind)/\(.metadata.ownerReferences[0].name)"'
echo "  data volume of the pod: $(k get pod nodisk-0 -o json | jq -c '.spec.volumes[]|select(.name=="data")')"
k get hi nodisk -o json | jq -r '.status.conditions[]|select(.type=="StorageReady")|"  StorageReady=\(.status) \(.reason): \(.message)"'
echo "== a larger size"; kubectl patch storageclass standard -p '{"allowVolumeExpansion":true}' | sed 's/^/  /'
k patch hi disk --type=merge -p '{"spec":{"storage":{"persistence":{"size":"2Gi"}}}}' 2>&1 | sed 's/^/  /'; sleep 60
echo "  spec: $(k get hi disk -o jsonpath='{.spec.storage.persistence.size}'), PVC request: $(k get pvc disk-data -o jsonpath='{.spec.resources.requests.storage}')"
k get hi disk -o json | jq -r '.status.conditions[]|select(.type=="StorageReady")|"  StorageReady=\(.status) \(.reason): \(.message)"'
echo "== existingClaim (docs/conditions.md)"; inst claim '{storage: {persistence: {existingClaim: mine}}}' | kubectl create --dry-run=server --validate=strict -f - 2>&1 | sed 's/^/  /' || true
