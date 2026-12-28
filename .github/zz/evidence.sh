#!/bin/bash
# Auto-update against a registry inside the cluster. Two repositories: in "good" the newer tag works, in "broken" it exits at once.
# The agent is a stand-in that answers GET /health on 8443, so the operator's own logic is what is measured.
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns agents
kubectl -n agents create deploy registry --image=registry:2 --port=5000; kubectl -n agents expose deploy registry --port=5000; kubectl -n agents rollout status deploy/registry --timeout=3m
# The operator lists tags over plain http only from a private IP or localhost.
REG=$(kubectl -n agents get svc registry -o jsonpath='{.spec.clusterIP}'):5000; echo "registry $REG"
mkdir -p /tmp/img; cat > /tmp/img/serve.py <<'PY'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self): self.send_response(200); self.end_headers(); self.wfile.write(b'{"status":"ok"}')
http.server.HTTPServer(("0.0.0.0", 8443), H).serve_forever()
PY
printf 'FROM python:3.13-alpine\nCOPY serve.py /serve.py\nENTRYPOINT ["python","-u","/serve.py"]\n' > /tmp/img/Dockerfile
docker build -q -t ok /tmp/img; printf 'FROM python:3.13-alpine\nENTRYPOINT ["false"]\n' > /tmp/img/D2; docker build -q -t bad -f /tmp/img/D2 /tmp/img
docker tag ok $REG/good:v1.0.0; docker tag ok $REG/good:v1.1.0; docker tag ok $REG/broken:v1.0.0; docker tag bad $REG/broken:v1.1.0
kind load docker-image --name hermes-conformance $REG/good:v1.0.0 $REG/good:v1.1.0 $REG/broken:v1.0.0 $REG/broken:v1.1.0
kubectl -n agents port-forward deploy/registry 5000:5000 >/dev/null & sleep 3
for i in good:v1.0.0 good:v1.1.0 broken:v1.0.0 broken:v1.1.0; do docker tag $REG/$i localhost:5000/$i; docker push -q localhost:5000/$i; done
# "real": the published agent image under two tags. The registry only lists the tags; the node already has the image.
AG=ghcr.io/stubbi/hermes-agent:v0.16.0; N=hermes-conformance-control-plane
docker exec $N ctr -n k8s.io images pull $AG >/dev/null; for v in v1.0.0 v1.1.0; do docker exec $N ctr -n k8s.io images tag $AG $REG/real:$v; docker tag ok localhost:5000/real:$v; docker push -q localhost:5000/real:$v; done
inst() { cat <<YAML
---
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: $1, namespace: agents}
spec:
  image: {repository: $REG/$1, tag: v1.0.0}
  storage: {persistence: {enabled: true, size: 1Gi}}
  resources: {requests: {cpu: 50m, memory: 64Mi}}
  autoUpdate: {enabled: false, source: {registry: $REG/$1, channel: "1.x"}, pollInterval: 1m, backupBeforeUpdate: false, rollback: {enabled: true, probeFailureThreshold: 3}}
YAML
}
for n in $(seq 60); do { inst good; inst broken; inst real; } | kubectl apply --validate=strict -f - 2>/tmp/e && break; sleep 2; done
watch1() { i=$1; t0=$(date +%s); last=; end=$((t0+$2)); while [ $(date +%s) -lt $end ]; do
  l=$(kubectl -n agents get hi/$i sts/$i -o json 2>/dev/null | jq -r '.items as [$h,$s]|"StatefulSet image=\($s.spec.template.spec.containers[0].image|split(":")[-1]) | status: current=\($h.status.autoUpdate.currentTag // "-") target=\($h.status.autoUpdate.targetTag // "-") lastSuccess=\($h.status.autoUpdate.lastSuccessTag // "-") lastFailed=\($h.status.autoUpdate.lastFailedTag // "-") probeFailures=\($h.status.autoUpdate.probeFailures // 0) AutoUpdated=\((($h.status.conditions // [])[]|select(.type=="AutoUpdated")|"\(.status)/\(.reason)") // "-")"' 2>/dev/null || true)
  p=$(kubectl -n agents get pod $i-0 -o jsonpath='{.spec.containers[0].image} {.status.containerStatuses[0].ready}' 2>/dev/null | sed 's/.*://' || true)
  [ "$l$p" = "$last" ] || printf '%s %4ds  %s | pod=%s\n' $i $(($(date +%s)-t0)) "$l" "$p"; last="$l$p"; sleep 0.3; done; }
for i in good broken real; do until kubectl -n agents get sts $i >/dev/null 2>&1; do sleep 1; done; kubectl -n agents rollout status sts/$i --timeout=5m | tail -1; done
echo "== all run v1.0.0; switch auto-update on"; for i in good broken real; do kubectl -n agents patch hi $i --type=merge -p '{"spec":{"autoUpdate":{"enabled":true}}}'; done
sleep 5; kubectl -n agents get events -o json | jq -r '.items[]|select(.reason=="AutoUpdateListTagsFailed")|.message' > /tmp/lt; if [ -s /tmp/lt ]; then cat /tmp/lt; exit 1; fi
D=${WATCH:-420}; watch1 good $D & a=$!; watch1 broken $D & b=$!; watch1 real $D & c=$!; wait $a $b $c
for i in good broken real; do echo "RESULT $i | pod runs $(kubectl -n agents get pod $i-0 -o jsonpath='{.spec.containers[0].image}' | sed 's/.*://') ready=$(kubectl -n agents get pod $i-0 -o jsonpath='{.status.containerStatuses[0].ready}') | status says $(kubectl -n agents get hi $i -o jsonpath='current={.status.autoUpdate.currentTag} lastSuccess={.status.autoUpdate.lastSuccessTag} lastFailed={.status.autoUpdate.lastFailedTag}')"; done
kubectl -n agents get events --sort-by=.lastTimestamp | grep -i autoupdate | cut -c1-200 || true
echo "== probe events per pod UID"; kubectl -n agents get events -o json | jq -r '.items[]|select(.reason=="Unhealthy" or .reason=="FailedMount")|"\(.involvedObject.name) uid=\(.involvedObject.uid[0:8]) x\(.count // 1) last=\(.lastTimestamp) \(.message[0:110])"' | sort || true
kubectl -n agents get hi broken -o json | jq -r '.status.conditions[]|select(.type|startswith("AutoUpdate"))|"RESULT broken condition \(.type)=\(.status) \(.reason): \(.message)"'
