#!/bin/bash
# An instance that is stored while the webhook is off, compared with the same one stored with the webhook on.
set -euo pipefail
k() { kubectl -n agents "$@"; }
say() { echo "== $*"; }
kubectl create ns agents >/dev/null
F='.spec|{image,size:.storage.persistence.size,networkPolicy:(.security.networkPolicy|{enabled,allowDNS}),service:.networking.service.type,metrics:.observability.metrics,serviceMonitor:.observability.serviceMonitor.enabled,prometheusRule:.observability.prometheusRule.enabled,logging:.observability.logging}'
P='{image: {tag: v0.16.0}, storage: {persistence: {enabled: true}}, security: {networkPolicy: {allowedEgressCIDRs: ["10.0.0.0/8"]}}, networking: {service: {annotations: {a: b}}}, observability: {metrics: {enabled: true}, serviceMonitor: {interval: 60s}, prometheusRule: {additionalRules: []}, logging: {level: info}}}'
inst() { printf -- '---\napiVersion: hermes.agent/v1\nkind: HermesInstance\nmetadata: {name: %s, namespace: agents}\nspec: %s\n' "$1" "$2"; }
objects() { for n in $(seq "$2"); do k get sts/$1 svc/$1 netpol/$1 pvc/$1-data >/dev/null 2>&1 && { echo "  $1: all objects after about $((n*2)) s"; return; }; sleep 2; done; echo "  $1: MISSING after $(($2*2)) s:"; k get sts/$1 svc/$1 netpol/$1 pvc/$1-data 2>&1 | grep NotFound | sed 's/^/    /' || true; k get hi $1 -o json | jq -r '.status.conditions[]?|select(.status!="True")|"    \(.type)=\(.status) \(.reason): \(.message)"'; }
for n in $(seq 60); do inst whon "$P" | kubectl apply -f - >/dev/null 2>/tmp/e && break; sleep 2; done
say "webhook on"; echo "  stored: $(k get hi whon -o json | jq -c "$F")"; objects whon 60
helm -n hermes-system upgrade hermes-operator charts/hermes-operator --reuse-values --set webhook.enabled=false > /tmp/h.log 2>&1 || { cat /tmp/h.log; exit 1; }
kubectl -n hermes-system rollout status deploy --timeout=3m | tail -1; kubectl get mutatingwebhookconfiguration,validatingwebhookconfiguration -o name | grep -i hermes || echo "  no webhook configuration of the operator left"
inst whoff "$P" | kubectl apply -f - >/dev/null; say "webhook off"; echo "  stored: $(k get hi whoff -o json | jq -c "$F")"; objects whoff 90
say "operator"; kubectl -n hermes-system get pods -o wide | sed 's/^/  /'; kubectl -n hermes-system get deploy -o json | jq -c '.items[].spec.template.spec.containers[0].args' | sed 's/^/  args: /'
kubectl -n hermes-system logs deploy/hermes-operator --all-pods=true --tail=400 2>/dev/null | grep -vi 'debug' | cut -c1-420 | tail -45 | sed 's/^/  /'
kubectl -n hermes-system get pods -o json | jq -r '.items[]|"  \(.metadata.name) restarts=\(.status.containerStatuses[0].restartCount) \(.status.containerStatuses[0].lastState|tostring|.[0:300])"'
norm() { for t in sts svc netpol; do k get $t "$1" -o json | jq -S '.spec|del(.clusterIP,.clusterIPs)|walk(if type=="object" then with_entries(select(.key|test("hash")|not)) else . end)'; done | sed "s/$1/NAME/g"; k get pvc "$1-data" -o json | jq -S '.spec|del(.volumeName)' | sed "s/$1/NAME/g"; }
say "compare"; norm whon > /tmp/on; norm whoff > /tmp/off; echo "  lines compared: $(wc -l < /tmp/on)"; diff /tmp/on /tmp/off && echo "  StatefulSet, Service, NetworkPolicy and claim are the same as with the webhook"
