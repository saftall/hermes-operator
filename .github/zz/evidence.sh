#!/bin/bash
# Roll three instances in the middle of a 45 s model call and record whether the run survives.
set -euo pipefail
cat > /tmp/stub.py <<'PY'
import http.server, json, time
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, o):
        b = json.dumps(o).encode(); self.send_response(200); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self): self.send({"object": "list", "data": [{"id": "stub", "object": "model", "context_length": 200000}]})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        print("LLM call start", flush=True); time.sleep(45)
        try:
            if body.get("stream"):
                self.send_response(200); self.send_header("content-type", "text/event-stream"); self.end_headers()
                for d, f in (({"role": "assistant", "content": "finished"}, None), ({}, "stop")):
                    self.wfile.write(("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "created": 1, "model": "stub", "choices": [{"index": 0, "delta": d, "finish_reason": f}]}) + "\n\n").encode())
                self.wfile.write(b"data: [DONE]\n\n")
            else:
                self.send({"id": "x", "object": "chat.completion", "created": 1, "model": "stub", "choices": [{"index": 0, "message": {"role": "assistant", "content": "finished"}, "finish_reason": "stop"}], "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}})
            print("LLM call answered", flush=True)
        except Exception as e: print("LLM client gone:", type(e).__name__, flush=True)
http.server.ThreadingHTTPServer(("127.0.0.1", 9000), H).serve_forever()
PY
kubectl -n hermes-system get deploy; kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns agents
probe='{"apiVersion":"hermes.agent/v1","kind":"HermesInstance","metadata":{"name":"probe","namespace":"agents"},"spec":{"image":{"tag":"v0.16.0"}}}'
for n in $(seq 60); do echo "$probe" | kubectl create --dry-run=server -f - >/dev/null 2>/tmp/probe.err && break; sleep 2; done; echo "webhook answers after $n tries"
kubectl -n agents create configmap stub --from-file=stub.py=/tmp/stub.py
inst() { # name, availability yaml, extra env yaml
cat <<YAML
---
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: $1, namespace: agents}
spec:
  image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}
  storage: {persistence: {enabled: true, size: 1Gi}}
  resources: {requests: {cpu: 200m, memory: 512Mi}, limits: {cpu: "2", memory: 3Gi}}
  config: {raw: {model: {default: stub, provider: custom, base_url: "http://127.0.0.1:9000/v1", api_key: x}}}
  $2
  env: [{name: ROLL, value: "1"}$3]
  extraVolumes: [{name: stub, configMap: {name: stub}}]
  sidecars:
    - {name: llm, image: "python:3.13-slim", command: [sh, -c, "trap '' TERM; exec python -u /c/stub.py"], volumeMounts: [{name: stub, mountPath: /c}]}
YAML
}
S6=', {name: S6_KILL_GRACETIME, value: "110000"}'; G='availability: {terminationGracePeriodSeconds: 120}'
{ inst a-default "" ""; inst b-grace "$G" ""; inst c-grace-s6 "$G" "$S6"; } | tee /tmp/inst.yaml | kubectl apply --validate=strict -f -
for i in a-default b-grace c-grace-s6; do until kubectl -n agents get sts $i >/dev/null 2>&1; do sleep 1; done; done
for i in a-default b-grace c-grace-s6; do kubectl -n agents rollout status sts/$i --timeout=6m; done
for i in a-default b-grace c-grace-s6; do echo "$i pod template grace: $(kubectl -n agents get sts $i -o jsonpath='{.spec.template.spec.terminationGracePeriodSeconds}')"; done
one() {
  i=$1; key=$(kubectl -n agents get secret $i-gateway-tokens -o json | jq -r '.data|to_entries[0].value' | base64 -d); uid=$(kubectl -n agents get pod $i-0 -o jsonpath='{.metadata.uid}')
  kubectl -n agents exec $i-0 -c llm -- python -u -c "
import urllib.request,json,time
t=time.time(); r=urllib.request.Request('http://127.0.0.1:8443/v1/chat/completions',data=json.dumps({'model':'hermes-agent','messages':[{'role':'user','content':'hi'}]}).encode(),headers={'content-type':'application/json','authorization':'Bearer $key'})
try: b=json.loads(urllib.request.urlopen(r,timeout=170).read()); print('run finished after %.0fs: %r'%(time.time()-t,b['choices'][0]['message']['content'][:60]))
except Exception as e: print('run lost after %.0fs: %s'%(time.time()-t,type(e).__name__))" > /tmp/$i.client 2>&1 &
  c=$!; sleep 8
  kubectl -n agents get pod $i-0 -w -o json --output-watch-events | jq --unbuffered -rc '.object|select(.metadata.uid=="'$uid'")|.status.containerStatuses[]?|select(.name=="hermes")|.state.terminated//empty|"exit \(.exitCode) at \(.finishedAt)"' > /tmp/$i.state & w=$!
  s=$(date +%s); kubectl -n agents patch hermesinstance $i --type=json -p '[{"op":"replace","path":"/spec/env/0/value","value":"2"}]' >/dev/null
  until [ "$(kubectl -n agents get pod $i-0 -o jsonpath='{.metadata.uid}' 2>/dev/null)" != "$uid" ]; do sleep 1; done
  wait $c || true; kill $w || true
  st=$(tail -1 /tmp/$i.state); echo "RESULT $i | $(cat /tmp/$i.client) | hermes container: ${st%% at*}, $(( $(date -d "${st##* at }" +%s) - s )) s after the rollout started"
}
for i in a-default b-grace c-grace-s6; do one $i & done; wait
for i in a-default b-grace c-grace-s6; do kubectl -n agents rollout status sts/$i --timeout=6m; done
echo "== repeated reconciles leave the StatefulSet alone"
g1=$(kubectl -n agents get sts c-grace-s6 -o jsonpath='{.metadata.generation}'); for n in 1 2 3 4 5; do kubectl -n agents annotate hermesinstance c-grace-s6 poke=$n --overwrite >/dev/null; sleep 2; done
g2=$(kubectl -n agents get sts c-grace-s6 -o jsonpath='{.metadata.generation} {.spec.template.spec.terminationGracePeriodSeconds}'); echo "generation before=$g1 after=$g2"
echo "== a negative value is refused"
kubectl -n agents patch hermesinstance a-default --type=merge -p '{"spec":{"availability":{"terminationGracePeriodSeconds":-1}}}' 2>&1 || true
