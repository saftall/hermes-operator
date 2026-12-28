#!/bin/bash
# Do the workspace fields reach the agent's data directory, and does the autoscaler keep its replica count?
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns agents
kubectl -n agents create configmap extra --from-literal=extra.md=from-configmap
cat > /tmp/i.yaml <<'YAML'
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: seed, namespace: agents}
spec:
  image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}
  storage: {persistence: {enabled: true, size: 1Gi}}
  workspace:
    initialFiles:
      - {path: SOUL.md, content: "seeded soul"}
      - {path: notes/finance/2026.md, content: "seeded note"}
    initialDirs: [projects/demo]
    configMapRef: {name: extra}
---
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: scaled, namespace: agents}
spec:
  image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}
  storage: {persistence: {enabled: true, size: 1Gi}}
  availability: {horizontalPodAutoscaler: {enabled: true, minReplicas: 2, maxReplicas: 3}}
YAML
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/i.yaml 2>/tmp/e && break; sleep 2; done
until kubectl -n agents get sts scaled >/dev/null 2>&1; do sleep 1; done
echo "== autoscaler: minReplicas 2; spec.replicas of the StatefulSet, 120 s"
t0=$(date +%s); last=; while [ $(date +%s) -lt $((t0+120)) ]; do
  l=$(kubectl -n agents get sts scaled -o jsonpath='spec.replicas={.spec.replicas} generation={.metadata.generation}'); [ "$l" = "$last" ] || printf '%4ds  %s  pods: %s\n' $(($(date +%s)-t0)) "$l" "$(kubectl -n agents get pods -l app.kubernetes.io/instance=scaled --no-headers 2>/dev/null | awk '{print $1"="$3}' | xargs)"; last=$l; sleep 0.4; done
echo "RESULT autoscaler: $(kubectl -n agents get hpa -o jsonpath='{range .items[*]}min={.spec.minReplicas} current={.status.currentReplicas} desired={.status.desiredReplicas}{end}'); StatefulSet $l; managers of spec.replicas: $(kubectl -n agents get sts scaled -o json --show-managed-fields | jq -r '[.metadata.managedFields[]|select(.fieldsV1["f:spec"]["f:replicas"]!=null)|.manager+(if .subresource then "/"+.subresource else "" end)]|join(", ")')"
kubectl -n agents get events | grep -E "SuccessfulRescale|SuccessfulCreate|SuccessfulDelete" | grep -i scaled | awk '{$1="";print}' | sort | uniq -c | cut -c1-170 | head -12
echo "== workspace"
kubectl -n agents rollout status sts/seed --timeout=6m | tail -1; sleep 10
x() { kubectl -n agents exec seed-0 -c hermes -- sh -c "$1" 2>&1 | tail -4; }
echo "RESULT mounted: $(x 'ls /home/hermes/.hermes-workspace-seed' | xargs)"
for f in SOUL.md notes/finance/2026.md projects/demo extra.md; do echo "RESULT /opt/data/$f: $(x "if [ -d /opt/data/$f ]; then echo directory; elif [ -f /opt/data/$f ]; then echo \"file: \$(head -c 60 /opt/data/$f | tr '\n' ' ')\"; else echo missing; fi")"; done
echo "RESULT init containers: $(kubectl -n agents get pod seed-0 -o jsonpath='{.spec.initContainers[*].name}')<end>"
