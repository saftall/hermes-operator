#!/bin/bash
# Honcho v3.9.0 with a real Postgres (pgvector) and the real agent image. The operator of main runs first, then this branch
# replaces it in place. Only the model is a stand-in: it speaks the OpenAI API on port 443 and logs what it is asked.
set -euo pipefail
MAIN=879e93d
k() { kubectl -n agents "$@"; }
say() { echo "== $*"; }
say "operator image: $(kubectl -n hermes-system get deploy -o jsonpath='{.items[*].spec.template.spec.containers[0].image}')"
kubectl create ns agents >/dev/null
k create secret generic hermes-honcho --from-literal=apiKey=k --from-literal=postgresPassword=pw --from-literal=databaseUri=postgresql+psycopg://honcho:pw@honcho-postgres:5432/honcho --from-literal=openaiApiKey=sk-stand-in >/dev/null
k apply -f examples/honcho/postgres.yaml >/dev/null

cat > /tmp/model.py <<'PY'
import http.server, json, base64, struct, time
FACT = "alice prefers the FACT-7341 trail"
def text(m):
    c = m.get("content") or ""
    return c if isinstance(c, str) else " ".join(p.get("text", "") for p in c if isinstance(p, dict))
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def send(self, body, ctype="application/json"):
        self.send_response(200); self.send_header("content-type", ctype); self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        self.send(json.dumps({"object": "list", "data": [{"id": "agent-model", "object": "model", "context_length": 200000}]}).encode())
    def do_POST(self):
        b = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        if self.path.endswith("/embeddings"):
            inp = b["input"] if isinstance(b["input"], list) else [b["input"]]
            vec = [0.01] * 1536
            enc = base64.b64encode(struct.pack("<1536f", *vec)).decode() if b.get("encoding_format") == "base64" else vec
            print("MODEL embeddings", b.get("model"), len(inp), flush=True)
            return self.send(json.dumps({"object": "list", "model": b.get("model"), "data": [{"object": "embedding", "index": i, "embedding": enc} for i in range(len(inp))], "usage": {"prompt_tokens": 1, "total_tokens": 1}}).encode())
        seen = FACT in " ".join(text(m) for m in b.get("messages", []))
        if b.get("model") == "agent-model":
            who, answer = "agent", "Noted."
            time.sleep(12 if "SLOW" in " ".join(text(m) for m in b.get("messages", [])) else 0)
        elif b.get("response_format"):
            who, answer = "honcho-structured", json.dumps({"explicit": [{"content": FACT}]})
        else:
            who, answer = "honcho-text", "No further insight."
        print("MODEL", self.path, "chat from", who, "model", b.get("model"), "| learned fact in the prompt:", seen, flush=True)
        if b.get("stream"):
            out = "".join("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "created": 1, "model": b["model"], "choices": [{"index": 0, "delta": d, "finish_reason": f}]}) + "\n\n" for d, f in (({"role": "assistant", "content": answer}, None), ({}, "stop"))) + "data: [DONE]\n\n"
            return self.send(out.encode(), "text/event-stream")
        self.send(json.dumps({"id": "x", "object": "chat.completion", "created": 1, "model": b.get("model"), "choices": [{"index": 0, "message": {"role": "assistant", "content": answer}, "finish_reason": "stop"}], "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}}).encode())
http.server.ThreadingHTTPServer(("0.0.0.0", 443), H).serve_forever()
PY
k create cm model --from-file=/tmp/model.py >/dev/null
k apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: Service
metadata: {name: model}
spec: {selector: {app: model}, ports: [{port: 443}]}
---
apiVersion: v1
kind: Pod
metadata: {name: model, labels: {app: model}}
spec:
  containers: [{name: model, image: "python:3.13-slim", command: [python, -u, /c/model.py], volumeMounts: [{name: c, mountPath: /c}]}]
  volumes: [{name: c, configMap: {name: model}}]
YAML
inst() { cat <<YAML
---
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: $1, namespace: agents}
spec:
  image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}
  config: {raw: {memory: {provider: honcho}, model: {default: agent-model, provider: custom, base_url: "http://model:443/v1", api_key: x}}}
  storage: {persistence: {enabled: true, size: 1Gi}}
  resources: {requests: {cpu: 100m, memory: 256Mi}}
  profileStore:
    honcho:
      enabled: true
      apiKeySecretRef: {name: hermes-honcho, key: apiKey}
YAML
}
E='[{"name":"DB_CONNECTION_URI","valueFrom":{"secretKeyRef":{"name":"hermes-honcho","key":"databaseUri"}}},{"name":"LLM_OPENAI_API_KEY","valueFrom":{"secretKeyRef":{"name":"hermes-honcho","key":"openaiApiKey"}}},{"name":"OPENAI_BASE_URL","value":"http://model:443/v1"},{"name":"DERIVER_FLUSH_ENABLED","value":"true"},{"name":"DERIVER_POLLING_STARTUP_JITTER_SECONDS","value":"0"}]'
{ inst old; echo "      env: $E"; echo '      additionalEgress: [{to: [{podSelector: {matchLabels: {app: honcho-postgres}}}], ports: [{protocol: TCP, port: 5432}]}]'; } > /tmp/i.yaml
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/i.yaml > /tmp/o 2>&1 && break; sleep 2; done; cat /tmp/o
hpod() { k get pods -l app.kubernetes.io/instance=$1-honcho -o json | jq -r '.items[] | "  \(.status.phase) | image \(.spec.containers[0].image) | " + ([(.status.initContainerStatuses//[])[], (.status.containerStatuses//[])[]] | map("\(.name): ready=\(.ready) restarts=\(.restartCount) \(.state.waiting.reason // .state.terminated.reason // "")") | join("; "))'; }
cond() { k get hi $1 -o json | jq -r '.status.conditions[]|select(.type=="ProfileStoreReady")|"  ProfileStoreReady=\(.status) \(.reason): \(.message)"'; }
claim() { k get pvc $1-honcho-data -o json 2>/dev/null | jq -r '"  claim \(.metadata.name) uid \(.metadata.uid) volume \(.spec.volumeName) \(.status.phase)"'; }
honchopolicy() { k get netpol $1-honcho -o json | jq -c '.spec.egress // "no egress rules: everything denied"' | sed 's/^/  egress: /'; }
k wait pod/model pod/honcho-postgres-0 --for=condition=Ready --timeout=4m >/dev/null
k rollout status sts/old --timeout=6m | tail -1; k rollout status deploy/old-honcho --timeout=6m | tail -1
sql() { k exec honcho-postgres-0 -- psql -U honcho -tAc "$1"; }
KEY=$(k get secret old-gateway-tokens -o jsonpath='{.data.api_server_key}' | base64 -d)
ask() { k exec model -- python -c '
import urllib.request, json, sys, time
key, session, message = sys.argv[1:]
t = time.time()
r = urllib.request.Request("http://old:8443/v1/chat/completions", data=json.dumps({"model": "hermes-agent", "messages": [{"role": "user", "content": message}]}).encode(), headers={"content-type": "application/json", "authorization": "Bearer " + key, "X-Hermes-Session-Key": session})
print("  agent answered after %.0f s: %s" % (time.time() - t, json.loads(urllib.request.urlopen(r, timeout=240).read())["choices"][0]["message"]["content"]))' "$KEY" "$1" "$2"; }

A="k exec old-0 -c hermes --"
state() { echo "  messages $(sql 'select count(*) from messages'), sessions $(sql 'select count(*) from sessions'), documents $(sql 'select count(*) from documents')"; }
say "the agent container"; $A sh -c 'id; ls -ld /opt/hermes /opt/hermes/.venv /opt/hermes/.venv/lib/python3*/site-packages; command -v uv; ls -d /opt/hermes/.venv/lib/python3*/site-packages/honcho* 2>&1; ps -eo user,args | grep -i "gateway run" | head -3' 2>&1 | sed 's/^/  /' || true
say "request 1, the model answers at once"; ask chat-one "Which trail do I like? I love hiking near Bergen."; state; sleep 45; state
$A sh -c 'ls -d /opt/hermes/.venv/lib/python3*/site-packages/honcho* 2>&1; ls -la /opt/data/logs' | sed 's/^/  /' || true
say "request 2, the model answers at once"; ask chat-one "Please recommend a trail."; sleep 10; state
say "request 3, the model takes 12 s"; ask chat-one "SLOW Please recommend a trail, I told you I love hiking near Bergen."; sleep 15; state
say "request 4, the model takes 12 s"; ask chat-one "SLOW And one more trail please."; sleep 45; state
k logs model | grep MODEL | sort | uniq -c | sed 's/^/  /'
say "agent logs about Honcho"; $A sh -c 'grep -rihE "honcho|lazy" /opt/data/logs | tail -40' | cut -c1-400 | sed 's/^/  /' || true; k logs old-0 -c hermes | grep -iE 'honcho|lazy|memory' | tail -20 | cut -c1-400 | sed 's/^/  /' || true
say "Honcho API log"; k logs deploy/old-honcho -c honcho | grep -vE '/health' | tail -60 | cut -c1-300 | sed 's/^/  /'
say "worker log"; k logs deploy/old-honcho -c deriver | tail -25 | cut -c1-300 | sed 's/^/  /'
