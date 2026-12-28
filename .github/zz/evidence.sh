#!/bin/bash
# Sample the Ready condition next to the StatefulSet's own rollout state while a change rolls out, then while suspended.
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns agents
cat > /tmp/i.yaml <<'YAML'
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: demo, namespace: agents}
spec:
  image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}
  storage: {persistence: {enabled: true, size: 1Gi}}
  env: [{name: ROLL, value: "1"}]
YAML
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/i.yaml 2>/tmp/e && break; sleep 2; done
kubectl -n agents wait hi demo --for=condition=Ready --timeout=7m
sample() { # seconds
  end=$(( $(date +%s) + $1 )); t0=$(date +%s%N); last=
  while [ $(date +%s) -lt $end ]; do
    line=$(kubectl -n agents get hi/demo sts/demo -o json | jq -r '.items as [$h,$s]|($h.status.conditions[]|select(.type=="Ready")) as $r|"Ready=\($r.status)(\($r.reason)) for generation \($r.observedGeneration) of \($h.metadata.generation), phase=\($h.status.phase) | StatefulSet: observed \($s.status.observedGeneration) of \($s.metadata.generation), updated=\($s.status.updatedReplicas // 0) ready=\($s.status.readyReplicas // 0) of \($s.spec.replicas), " + (if $s.status.currentRevision==$s.status.updateRevision then "rolled out" else "ROLLING" end)')
    [ "$line" = "$last" ] || printf '%6.1fs  %s\n' "$(echo "($(date +%s%N)-$t0)/1000000000" | bc -l)" "$line"; last=$line
  done; }
echo "== change one env value"
sample 90 & s=$!; sleep 1
kubectl -n agents patch hi demo --type=json -p '[{"op":"replace","path":"/spec/env/0/value","value":"2"}]'
t=$(date +%s%N); kubectl -n agents wait hi demo --for=condition=Ready --timeout=2m >/dev/null; e=$(date +%s%N)
echo "RESULT kubectl wait --for=condition=Ready returned after $(( (e-t)/1000000 )) ms; the running pod has ROLL=$(kubectl -n agents get pod demo-0 -o jsonpath='{.spec.containers[0].env[?(@.name=="ROLL")].value}' 2>/dev/null || echo none)"
wait $s
echo "== suspend"
sample 40 & s=$!; sleep 1; kubectl -n agents patch hi demo --type=merge -p '{"spec":{"suspended":true}}'; wait $s
echo "RESULT suspended: pods=$(kubectl -n agents get pods --no-headers 2>/dev/null | wc -l) Ready=$(kubectl -n agents get hi demo -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].reason}') phase=$(kubectl -n agents get hi demo -o jsonpath='{.status.phase}')"
