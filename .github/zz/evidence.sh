#!/bin/bash
# Rollback with two replicas (from the autoscaler, minReplicas 2). In "last" the new version only fails on ordinal 1, which a
# rolling update replaces first. In "first" ordinal 1 is fine on the new version and ordinal 0 fails.
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns agents
kubectl -n agents create deploy registry --image=registry:2 --port=5000; kubectl -n agents expose deploy registry --port=5000; kubectl -n agents rollout status deploy/registry --timeout=3m
REG=$(kubectl -n agents get svc registry -o jsonpath='{.spec.clusterIP}'):5000
mkdir -p /tmp/img; cat > /tmp/img/serve.py <<'PY'
import http.server, os, sys
bad = os.environ.get("BAD_ORDINAL", "")
if bad and os.uname().nodename.endswith("-" + bad): sys.exit("this version does not start on ordinal " + bad)
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self): self.send_response(200); self.end_headers(); self.wfile.write(b'{"status":"ok"}')
http.server.HTTPServer(("0.0.0.0", 8443), H).serve_forever()
PY
printf 'FROM python:3.13-alpine\nARG BAD=\nENV BAD_ORDINAL=$BAD\nCOPY serve.py /serve.py\nENTRYPOINT ["python","-u","/serve.py"]\n' > /tmp/img/Dockerfile
kubectl -n agents port-forward deploy/registry 5000:5000 >/dev/null & pf=$!; trap 'kill $pf' EXIT; sleep 3
b() { docker build -q --build-arg BAD=$2 -t $REG/$1 /tmp/img >/dev/null; docker tag $REG/$1 localhost:5000/$1; docker push -q localhost:5000/$1; I="${I:-} $REG/$1"; }
b last:v1.0.0 ""; b last:v1.1.0 1; b first:v1.0.0 ""; b first:v1.1.0 0; kind load docker-image --name hermes-conformance $I
inst() { cat <<YAML
---
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: $1, namespace: agents}
spec:
  image: {repository: $REG/$1, tag: v1.0.0}
  storage: {persistence: {enabled: true, size: 1Gi}}
  resources: {requests: {cpu: 50m, memory: 64Mi}}
  availability: {horizontalPodAutoscaler: {enabled: true, minReplicas: 2, maxReplicas: 2}}
  autoUpdate: {enabled: false, source: {registry: $REG/$1, channel: "1.x"}, pollInterval: 1m, backupBeforeUpdate: false, rollback: {enabled: true, probeFailureThreshold: 3}}
YAML
}
for n in $(seq 60); do { inst last; inst first; } | kubectl apply --validate=strict -f - >/tmp/o 2>&1 && break; sleep 2; done; echo "== apply output"; cat /tmp/o
state() { kubectl -n agents get sts,pod,hi -l app.kubernetes.io/instance=$1 -o json 2>/dev/null | jq -r '.items as $i|([$i[]|select(.kind=="StatefulSet")][0]) as $s|"StatefulSet \($s.spec.template.spec.containers[0].image|split(":")[-1]) | " + ([$i[]|select(.kind=="Pod")|"\(.metadata.name)=\(.spec.containers[0].image|split(":")[-1])/\(if (.status.containerStatuses[0].ready // false) then "ready" else "not ready" end)"]|join(" "))' 2>/dev/null || true; }
for i in last first; do for n in $(seq 180); do [ "$(kubectl -n agents get sts $i -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 2 ] && break; sleep 1; done; echo "$i before: $(state $i)"; done
for i in last first; do kubectl -n agents patch hi $i --type=merge -p '{"spec":{"autoUpdate":{"enabled":true}}}'; done
w() { t0=$(date +%s); l=; while [ $(date +%s) -lt $((t0+${WATCH:-480})) ]; do
  s="$(state $1) | lastFailed=$(kubectl -n agents get hi $1 -o jsonpath='{.status.autoUpdate.lastFailedTag}')"; [ "$s" = "$l" ] || printf '%-5s %4ds  %s\n' $1 $(($(date +%s)-t0)) "$s"; l=$s; sleep 0.5; done; }
w last & a=$!; w first & c=$!; wait $a $c
for i in last first; do echo "RESULT $i: $(state $i) | Ready=$(kubectl -n agents get hi $i -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}') lastFailed=$(kubectl -n agents get hi $i -o jsonpath='{.status.autoUpdate.lastFailedTag}')"; done
kubectl -n agents get events --sort-by=.lastTimestamp -o json | jq -r '.items[]|select(.reason|startswith("AutoUpdate"))|"EVENT \(.involvedObject.name) \(.reason): \(.message)"' | sort | uniq -c
