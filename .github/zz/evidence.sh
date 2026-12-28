#!/bin/bash
# What an instance gets from HermesClusterDefaults, depending on which other fields it sets.
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns agents
cat > /tmp/hcd.yaml <<'YAML'
apiVersion: hermes.agent/v1
kind: HermesClusterDefaults
metadata: {name: cluster}
spec:
  image: {repository: mirror.example.com/hermes-agent, tag: v0.16.0, pullPolicy: Always}
  registry: {pullSecretName: mirror-pull}
  storage: {persistence: {size: 10Gi, storageClassName: standard}}
  observability: {logging: {format: json, level: debug}, metrics: {port: 9191}}
  networking: {service: {type: NodePort}, networkPolicy: {enabled: false}}
YAML
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/hcd.yaml 2>/tmp/e && break; sleep 2; done; cat /tmp/e
inst() { printf 'apiVersion: hermes.agent/v1\nkind: HermesInstance\nmetadata: {name: %s, namespace: agents}\nspec: %s\n' "$1" "$2"; }
show() { echo "== spec: $2"; inst "$1" "$2" | kubectl create --dry-run=server -o json -f - 2>/tmp/w | jq -c '.spec|{image,persistence:.storage.persistence,service:.networking.service.type,metricsPort:.observability.metrics.port,logging:.observability.logging,networkPolicy:.security.networkPolicy.enabled}'; sed 's/^/   stderr: /' /tmp/w; }
show a '{}'
show b '{image: {tag: v0.16.0}}'
show c '{storage: {persistence: {enabled: true}}}'
show d '{networking: {service: {annotations: {a: b}}}}'
show e '{observability: {serviceMonitor: {enabled: false}}}'
show f '{observability: {logging: {level: info}}}'
show g '{observability: {metrics: {enabled: true}}}'
inst a '{}' | kubectl create -f -
until kubectl -n agents get sts a >/dev/null 2>&1; do sleep 1; done; sleep 5
echo "RESULT pod template imagePullSecrets: $(kubectl -n agents get sts a -o jsonpath='{.spec.template.spec.imagePullSecrets}')<end> serviceAccount imagePullSecrets: $(kubectl -n agents get sa a -o jsonpath='{.imagePullSecrets}')<end>"
echo "RESULT networking.networkPolicy.enabled=false in the defaults; NetworkPolicies of the instance: $(kubectl -n agents get netpol --no-headers 2>/dev/null | awk '{print $1}' | xargs)"
echo "RESULT cluster defaults conditions: $(kubectl get hermesclusterdefaults cluster -o jsonpath='{range .status.conditions[*]}{.type}={.status}({.reason}) {end}')"
