#!/bin/bash
# Apply every example to a real cluster with the operator and its webhooks, then run what can run without outside accounts.
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns agents
cat <<'YAML' | kubectl apply -f - >/dev/null
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: gp3}
provisioner: rancher.io/local-path
volumeBindingMode: WaitForFirstConsumer
YAML
for n in $(seq 60); do kubectl -n agents apply --dry-run=server --validate=strict -f examples/minimal/hermesinstance.yaml >/dev/null 2>&1 && break; sleep 2; done
ok=0; bad=0
for f in $(ls examples/*/*.yaml); do
  grep -q 'apiVersion: hermes.agent/v1' $f || continue
  if out=$(kubectl -n agents apply --dry-run=server --validate=strict -f $f 2>&1); then ok=$((ok+1)); echo "ACCEPTED $f"; else bad=$((bad+1)); echo "REJECTED $f"; echo "$out" | grep -oE 'unknown field "[^"]*"|must be of type[^:]*|is required[^"]*' | sort -u | head -12 | sed 's/^/           /'; fi
done
echo "RESULT accepted=$ok rejected=$bad"
[ "${1:-}" = dry ] && exit 0
echo "== minimal"
kubectl -n agents apply -f examples/minimal/hermesinstance.yaml
echo "== full-featured: prerequisites from its README, a node with its label"
kubectl label node --all workload=agents >/dev/null
for s in "hermes-telegram token" "hermes-discord token" "hermes-honcho apiKey" "hermes-tailscale authKey"; do set -- $s; kubectl -n agents create secret generic $1 --from-literal=$2=placeholder; done
kubectl -n agents create secret generic hermes-s3-creds --from-literal=S3_ACCESS_KEY_ID=a --from-literal=S3_SECRET_ACCESS_KEY=b --from-literal=RESTIC_PASSWORD=c
kubectl -n agents create configmap hermes-env --from-literal=LOG_FORMAT=json
kubectl -n agents apply -f examples/full-featured/hermesinstance.yaml
echo "== cluster-defaults, with the instance from its README"
kubectl -n agents rollout status sts/minimal --timeout=6m | tail -1
kubectl apply -f examples/cluster-defaults/clusterdefaults.yaml
sed -n "/^kubectl apply -n agents -f - <<'YAML'/,/^YAML/p" examples/cluster-defaults/README.md | sed '1d;$d' > /tmp/defaulted.yaml; cat /tmp/defaulted.yaml
kubectl -n agents apply --validate=strict -f /tmp/defaulted.yaml || true
echo "RESULT defaulted image: $(kubectl -n agents get hi defaulted -o jsonpath='{.spec.image}' 2>&1)"
echo "RESULT defaulted storage: $(kubectl -n agents get hi defaulted -o jsonpath='{.spec.storage}' 2>&1)"
echo "RESULT cluster-defaults status: $(kubectl get hcd cluster -o jsonpath='{.status.conditions[*].type}={.status.conditions[*].status} {.status.conditions[*].reason}')"
until kubectl -n agents get pod full-featured-0 >/dev/null 2>&1; do sleep 1; done
for n in $(seq 90); do r=$(kubectl -n agents get pod full-featured-0 -o jsonpath='{.status.containerStatuses[?(@.name=="hermes")].ready}'); [ "$r" = true ] && break; sleep 3; done
echo "RESULT minimal: $(kubectl -n agents get hi minimal --no-headers)"
echo "RESULT full-featured hermes container ready: $r; all containers: $(kubectl -n agents get pod full-featured-0 -o jsonpath='{range .status.containerStatuses[*]}{.name}={.ready} {end}')"
echo "== an instance that sets part of spec.storage: does the 10Gi cluster default still apply?"
cat <<'YAML' | kubectl apply -f - || true
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: partial, namespace: agents}
spec: {storage: {persistence: {enabled: true}}, observability: {serviceMonitor: {interval: 60s}}}
YAML
echo "RESULT partial storage: $(kubectl -n agents get hi partial -o jsonpath='{.spec.storage}') serviceMonitor: $(kubectl -n agents get hi partial -o jsonpath='{.spec.observability.serviceMonitor}')"
