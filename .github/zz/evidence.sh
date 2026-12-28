#!/bin/bash
# What an instance gets from HermesClusterDefaults when it sets a block in part. The operator of main runs first, then this
# branch replaces it in place, then the webhook is turned off.
set -euo pipefail
MAIN=879e93d
k() { kubectl -n agents "$@"; }
say() { echo "== $*"; }
( cd /tmp && git clone -q --filter=blob:none https://github.com/stubbi/hermes-operator main && cd main && git checkout -q $MAIN && make conformance-install IMG=hermes-operator:main ) > /tmp/main.log 2>&1 || { tail -40 /tmp/main.log; exit 1; }
image() { echo "  operator image: $(kubectl -n hermes-system get deploy -o jsonpath='{.items[*].spec.template.spec.containers[0].image}')"; }
kubectl create ns agents >/dev/null
inst() { printf -- '---\napiVersion: hermes.agent/v1\nkind: HermesInstance\nmetadata: {name: %s, namespace: agents}\nspec: %s\n' "$1" "$2"; }
F='.spec|{image,size:.storage.persistence.size,networkPolicy:(.security.networkPolicy|{enabled,allowDNS}),service:.networking.service.type,metrics:.observability.metrics,serviceMonitor:.observability.serviceMonitor.enabled,prometheusRule:.observability.prometheusRule.enabled,logging:.observability.logging}'
show() { echo "  spec: $1"; inst dry "$1" | kubectl create --dry-run=server -o json -f - 2>/tmp/w | jq -c "$F" | sed 's/^/    /' || true; sed 's/^/    stderr: /' /tmp/w; }
P='{image: {tag: v0.16.0}, storage: {persistence: {enabled: true}}, security: {networkPolicy: {allowedEgressCIDRs: ["10.0.0.0/8"]}}, networking: {service: {annotations: {a: b}}}, observability: {metrics: {enabled: true}, serviceMonitor: {interval: 60s}, prometheusRule: {additionalRules: []}, logging: {level: info}}}'
E='{image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0, pullPolicy: IfNotPresent}, storage: {persistence: {enabled: true, size: 1Gi}}, security: {networkPolicy: {enabled: true, allowDNS: true}}, networking: {service: {type: ClusterIP}}, observability: {metrics: {enabled: true, port: 9090, secure: false}, serviceMonitor: {enabled: false}, prometheusRule: {enabled: false}, logging: {format: text, level: info}}}'
table() { show "$P"; show "$E"; }
for n in $(seq 60); do inst probe "$P" | kubectl create --dry-run=server -f - >/dev/null 2>/tmp/e && break; sleep 2; done
say "MAIN, no cluster defaults"; image; table | tee /tmp/main-none; show "{}"
{ inst before "$P"; inst beforefull "$E"; } | kubectl apply --validate=strict -f - >/dev/null
cat > /tmp/hcd.yaml <<'YAML'
apiVersion: hermes.agent/v1
kind: HermesClusterDefaults
metadata: {name: cluster}
spec:
  image: {repository: mirror.example.com/hermes-agent, tag: v0.15.0, pullPolicy: Always}
  storage: {persistence: {size: 10Gi}}
  security: {networkPolicy: {enabled: false, allowDNS: false}}
  networking: {service: {type: NodePort}}
  observability: {metrics: {port: 9191, secure: true}, serviceMonitor: {enabled: true}, prometheusRule: {enabled: true}, logging: {format: json, level: debug}}
YAML
kubectl apply --validate=strict -f /tmp/hcd.yaml >/dev/null; sleep 5
say "MAIN, with cluster defaults"; table; show "{}"
inst mid "$P" | kubectl apply --validate=strict -f - >/dev/null
all() { k get hi,sts,svc,netpol,pvc,pods -o json | jq -S '[.items[]|{k:.kind,n:.metadata.name,uid:.metadata.uid,g:.metadata.generation,spec:(.spec|del(.nodeName))}]|sort_by(.k,.n)'; }
k rollout status sts/before --timeout=6m | tail -1; k rollout status sts/beforefull --timeout=6m | tail -1
for n in $(seq 40); do all > /tmp/a; sleep 3; all > /tmp/b; cmp -s /tmp/a /tmp/b && break; done; cp /tmp/b /tmp/before.json

say "UPGRADE to this branch"
make conformance-install IMG=hermes-operator:dev > /tmp/up.log 2>&1 || { tail -40 /tmp/up.log; exit 1; }; image
for n in $(seq 60); do inst probe '{image: {tag: x}}' | kubectl create --dry-run=server -o jsonpath='{.spec.image.repository}' -f - 2>/dev/null | grep -q mirror && break; sleep 2; done; sleep 30
all > /tmp/after.json; echo "  objects: $(jq length /tmp/before.json) before, $(jq length /tmp/after.json) after"; diff /tmp/before.json /tmp/after.json && echo "  every instance, StatefulSet, Service, NetworkPolicy, claim and pod: same uid, generation and spec"
say "an existing instance that is written again"; k annotate hi before touched=1 >/dev/null; k annotate hi mid touched=1 >/dev/null; sleep 10; all > /tmp/after2.json; diff /tmp/before.json /tmp/after2.json && echo "  still the same"
say "BRANCH, with cluster defaults"; table; show "{}"
say "make an existing instance follow the cluster defaults"
repo() { k get hi before -o jsonpath='{.spec.image.repository}'; }
echo "  stored: $(repo)"; inst before "$P" | kubectl apply -f - | sed 's/^/  apply without the field: /'; echo "  stored: $(repo)"
k patch hi before --type=json -p '[{"op":"remove","path":"/spec/image/repository"}]' | sed 's/^/  remove the field: /'; echo "  stored: $(repo)"
for n in $(seq 30); do k get sts before -o jsonpath='{.spec.template.spec.containers[0].image}' | grep -q mirror && break; sleep 1; done; echo "  StatefulSet image: $(k get sts before -o jsonpath='{.spec.template.spec.containers[0].image}')"
say "BRANCH, no cluster defaults"; kubectl delete hcd cluster >/dev/null; sleep 5; table | tee /tmp/branch-none; diff /tmp/main-none /tmp/branch-none && echo "  same as on main"; show "{}"

say "BRANCH, webhook off"
inst webhook-on "$P" | kubectl apply -f - >/dev/null
helm -n hermes-system upgrade "$(helm -n hermes-system list -q | head -1)" charts/hermes-operator --reuse-values --set webhook.enabled=false > /tmp/h.log 2>&1 || { cat /tmp/h.log; exit 1; }
kubectl -n hermes-system rollout status deploy --timeout=3m | tail -1; kubectl get mutatingwebhookconfiguration,validatingwebhookconfiguration -o name | grep -i hermes || echo "  no webhook configuration of the operator left"
inst webhook-off "$P" | kubectl apply -f - >/dev/null; echo "  stored: $(k get hi webhook-off -o json | jq -c "$F")"
norm() { for t in sts svc netpol; do k get $t "$1" -o json | jq -S '.spec|del(.clusterIP,.clusterIPs)|walk(if type=="object" then with_entries(select(.key|test("hash")|not)) else . end)'; done | sed "s/$1/NAME/g"; k get pvc "$1-data" -o json | jq -S '.spec|del(.volumeName)' | sed "s/$1/NAME/g"; }
for n in $(seq 60); do k get sts webhook-off >/dev/null 2>&1 && k get netpol webhook-off >/dev/null 2>&1 && k get pvc webhook-off-data >/dev/null 2>&1 && break; sleep 2; done; k rollout status sts/webhook-off --timeout=6m | tail -1
norm webhook-on > /tmp/on; norm webhook-off > /tmp/off; echo "  lines compared: $(wc -l < /tmp/on)"; diff /tmp/on /tmp/off && echo "  StatefulSet, Service, NetworkPolicy and claim are the same as with the webhook"
