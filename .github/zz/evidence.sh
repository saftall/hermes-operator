#!/bin/bash
# Honcho v3.9.0 with a real Postgres (pgvector) and the real agent image. The operator of main runs first, then this branch
# replaces it in place. Only the model is a stand-in: it speaks the OpenAI API on port 443, takes 3 seconds for an answer to
# the agent and logs what it is asked. Asked to "look it up", it calls the honcho_search tool of the agent once.
set -euo pipefail
MAIN=879e93d
k() { kubectl -n agents "$@"; }
say() { echo "== $*"; }
( cd /tmp && git clone -q --filter=blob:none https://github.com/stubbi/hermes-operator main && cd main && git checkout -q $MAIN && make conformance-install IMG=hermes-operator:main ) > /tmp/main.log 2>&1 || { tail -40 /tmp/main.log; exit 1; }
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
        if self.path.startswith("/api/"): return self.send(b"{}")  # the agent asks whether this is an Ollama
        if self.path.endswith("/embeddings"):
            inp = b["input"] if isinstance(b["input"], list) else [b["input"]]
            vec = [0.01] * 1536
            enc = base64.b64encode(struct.pack("<1536f", *vec)).decode() if b.get("encoding_format") == "base64" else vec
            print("MODEL embeddings", b.get("model"), len(inp), flush=True)
            return self.send(json.dumps({"object": "list", "model": b.get("model"), "data": [{"object": "embedding", "index": i, "embedding": enc} for i in range(len(inp))], "usage": {"prompt_tokens": 1, "total_tokens": 1}}).encode())
        call = None
        seen = FACT in " ".join(text(m) for m in b.get("messages", []))
        if b.get("model") == "agent-model":
            who, answer = "agent", "Noted."; time.sleep(3)
            last = b["messages"][-1]
            if last.get("role") == "user" and "look it up" in text(last) and any(t["function"]["name"] == "honcho_search" for t in b.get("tools", [])): call = {"index": 0, "id": "call_1", "type": "function", "function": {"name": "honcho_search", "arguments": json.dumps({"query": "trail"})}}
            if last.get("role") == "tool": print("MODEL tool result:", text(last)[:200].replace("\n", " "), flush=True)
        elif b.get("response_format"):
            who, answer = "honcho-structured", json.dumps({"explicit": [{"content": FACT}]})
        else:
            who, answer = "honcho-text", "No further insight."
        print("MODEL chat from", who, "model", b.get("model"), "| learned fact in the prompt:", seen, flush=True)
        if b.get("stream"):
            out = "".join("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "created": 1, "model": b["model"], "choices": [{"index": 0, "delta": d, "finish_reason": f}]}) + "\n\n" for d, f in (({"role": "assistant", "content": None, "tool_calls": [call]} if call else {"role": "assistant", "content": answer}, None), ({}, "tool_calls" if call else "stop"))) + "data: [DONE]\n\n"
            return self.send(out.encode(), "text/event-stream")
        self.send(json.dumps({"id": "x", "object": "chat.completion", "created": 1, "model": b.get("model"), "choices": [{"index": 0, "message": {"role": "assistant", "content": None, "tool_calls": [{k: v for k, v in call.items() if k != "index"}]} if call else {"role": "assistant", "content": answer}, "finish_reason": "tool_calls" if call else "stop"}], "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}}).encode())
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
{ inst old; inst oldtag; echo "      image: {tag: v3.9.0}"; } > /tmp/i.yaml
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/i.yaml > /tmp/o 2>&1 && break; sleep 2; done; cat /tmp/o
hpod() { k get pods -l app.kubernetes.io/instance=$1-honcho -o json | jq -r '.items[] | "  \(.status.phase) | image \(.spec.containers[0].image) | " + ([(.status.initContainerStatuses//[])[], (.status.containerStatuses//[])[]] | map("\(.name): ready=\(.ready) restarts=\(.restartCount) \(.state.waiting.reason // .state.terminated.reason // "")") | join("; "))'; }
cond() { k get hi $1 -o json | jq -r '.status.conditions[]|select(.type=="ProfileStoreReady")|"  ProfileStoreReady=\(.status) \(.reason): \(.message)"'; }
claim() { k get pvc $1-honcho-data -o json 2>/dev/null | jq -r '"  claim \(.metadata.name) uid \(.metadata.uid) volume \(.spec.volumeName) \(.status.phase)"'; }
honchopolicy() { k get netpol $1-honcho -o json | jq -c '.spec.egress // "no egress rules: everything denied"' | sed 's/^/  egress: /'; }
k wait pod/model pod/honcho-postgres-0 --for=condition=Ready --timeout=4m >/dev/null
for n in $(seq 100); do hpod old | grep -q ImagePull && [ "$(k get pods -l app.kubernetes.io/instance=oldtag-honcho -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')" -ge 1 ] 2>/dev/null && break; sleep 2; done
say "MAIN, default image"; echo "  stored tag: $(k get hi old -o jsonpath='{.spec.profileStore.honcho.image.tag}')"; hpod old; cond old; honchopolicy old
say "MAIN, image tag v3.9.0"; hpod oldtag; cond oldtag; k logs deploy/oldtag-honcho --previous 2>/dev/null | grep -i "refused\|startup failed" | sort -u | head -3 | cut -c1-200 | sed 's/^/  log: /' || true
k rollout status sts/old --timeout=6m | tail -1
kubectl -n agents run mark --image=busybox:1.37 --restart=Never --overrides='{"spec":{"containers":[{"name":"mark","image":"busybox:1.37","command":["sh","-c","mkdir -p /d/snapshots && echo before-the-upgrade > /d/snapshots/mark"],"volumeMounts":[{"name":"d","mountPath":"/d"}]}],"volumes":[{"name":"d","persistentVolumeClaim":{"claimName":"old-honcho-data"}}]}}' >/dev/null
k wait pod/mark --for=jsonpath='{.status.phase}'=Succeeded --timeout=2m >/dev/null; k delete pod mark --wait=false >/dev/null
claim old | tee /tmp/claim1; agent=$(k get pod old-0 -o jsonpath='{.metadata.uid}')

say "UPGRADE to this branch"
make conformance-install IMG=hermes-operator:dev > /tmp/up.log 2>&1 || { tail -40 /tmp/up.log; exit 1; }
echo "  operator image: $(kubectl -n hermes-system get deploy -o jsonpath='{.items[*].spec.template.spec.containers[0].image}')"
for n in $(seq 90); do hpod old | grep -q "honcho:v3.9.0.*migrate.*restarts=[1-9]" && break; sleep 2; done
say "after the upgrade, nothing else changed"; echo "  stored tag: $(k get hi old -o jsonpath='{.spec.profileStore.honcho.image.tag}')"; hpod old; cond old; claim old > /tmp/claim2; cat /tmp/claim2; cmp -s /tmp/claim1 /tmp/claim2 && echo "  same claim" || echo "  CLAIM CHANGED"
[ "$(k get pod old-0 -o jsonpath='{.metadata.uid}')" = "$agent" ] && echo "  agent pod not restarted" || echo "  AGENT POD RESTARTED"
k annotate hi old touched=1 2>&1 | sed 's/^/  /'
say "database and model set, no egress rule for the database"
E='[{"name":"DB_CONNECTION_URI","valueFrom":{"secretKeyRef":{"name":"hermes-honcho","key":"databaseUri"}}},{"name":"LLM_OPENAI_API_KEY","valueFrom":{"secretKeyRef":{"name":"hermes-honcho","key":"openaiApiKey"}}},{"name":"OPENAI_BASE_URL","value":"http://model:443/v1"},{"name":"DERIVER_FLUSH_ENABLED","value":"true"},{"name":"DERIVER_POLLING_STARTUP_JITTER_SECONDS","value":"0"}]'
k patch hi old --type=merge -p "{\"spec\":{\"profileStore\":{\"honcho\":{\"env\":$E}}}}" 2>&1 | sed 's/^/  /'
sleep 45; hpod old; k logs deploy/old-honcho -c migrate 2>/dev/null | grep -i "timeout\|timed out\|failed\|refused" | tail -1 | cut -c1-220 | sed 's/^/  log: /' || true
say "with the rule from examples/honcho"
k patch hi old --type=merge -p '{"spec":{"profileStore":{"honcho":{"additionalEgress":[{"to":[{"podSelector":{"matchLabels":{"app":"honcho-postgres"}}}],"ports":[{"protocol":"TCP","port":5432}]}]}}}}' >/dev/null
s=$(date +%s); for n in $(seq 100); do cond old | grep -q "=True" && break; sleep 2; done; echo "  $(( $(date +%s) - s )) s later:"; hpod old; cond old; honchopolicy old
echo "  file on the claim, seen by Honcho: $(k exec deploy/old-honcho -c honcho -- cat /data/snapshots/mark)"; k logs deploy/old-honcho -c migrate | tail -1 | sed 's/^/  migrate: /'
sql() { k exec honcho-postgres-0 -- psql -U honcho -tAc "$1"; }
KEY=$(k get secret old-gateway-tokens -o jsonpath='{.data.api_server_key}' | base64 -d)
ask() { k exec model -- python -c '
import urllib.request, json, sys, time
key, session, message = sys.argv[1:]
t = time.time()
r = urllib.request.Request("http://old:8443/v1/chat/completions", data=json.dumps({"model": "hermes-agent", "messages": [{"role": "user", "content": message}]}).encode(), headers={"content-type": "application/json", "authorization": "Bearer " + key, "X-Hermes-Session-Key": session})
a = json.loads(urllib.request.urlopen(r, timeout=240).read())["choices"][0]["message"]["content"]; print("  agent answered after %.0f s: %s" % (time.time() - t, a))' "$KEY" "$1" "$2"; }
client() { k exec old-0 -c hermes -- /opt/hermes/.venv/bin/python -c 'import honcho; print("yes")' 2>/dev/null || echo no; }
say "agent request with the published agent image"; echo "  Honcho client in the image: $(client)"; ask chat-zero "Hello, do you remember me?"; sleep 20; echo "  messages in Postgres: $(sql 'select count(*) from messages')"; k exec old-0 -c hermes -- sh -c 'grep -h Honcho /opt/data/logs/agent.log | tail -1' | cut -c1-200 | sed 's/^/  agent log: /'
say "the agent image of this branch"; df -h / | tail -1 | awk '{print "  disk free before the build: "$4}'
docker build -q -t hermes-agent:honcho images/hermes-agent >/dev/null; docker save hermes-agent:honcho | docker exec -i hermes-conformance-control-plane ctr --namespace=k8s.io images import --digests --snapshotter=overlayfs - >/dev/null
k patch hi old --type=merge -p '{"spec":{"image":{"repository":"hermes-agent","tag":"honcho"}}}' >/dev/null; for n in $(seq 60); do k get sts old -o jsonpath='{.spec.template.spec.containers[0].image}' | grep -q honcho && break; sleep 1; done; k rollout status sts/old --timeout=8m | tail -1; echo "  Honcho client in the image: $(client)"; k exec old-0 -c hermes -- /opt/hermes/.venv/bin/python -c 'from importlib.metadata import version; print("  honcho-ai", version("honcho-ai"))'
say "agent request 1"; ask chat-one "Which trail do I like? I told you that I love hiking in the mountains near Bergen."
for n in $(seq 60); do [ "$(sql 'select count(*) from documents')" -ge 1 ] && break; sleep 2; done
echo "  messages stored in Postgres:"; sql "select '    ' || peer_name || ': ' || left(content, 90) from messages order by id"; echo "  learned by the worker:"; sql "select distinct '    ' || content from documents"
k logs model | grep MODEL | sort | uniq -c | sed 's/^/  /'
say "agent request 2, same chat"; before=$(k logs model | wc -l); ask chat-one "Which trail do I like? Please look it up in your memory."; k logs model | tail -n +$((before+1)) | grep "from agent\|tool result" | sort | uniq -c | sed 's/^/  /'
say "a new Honcho pod keeps everything"; m=$(sql 'select count(*) from messages'); k delete pod -l app.kubernetes.io/instance=old-honcho >/dev/null; k rollout status deploy/old-honcho --timeout=4m | tail -1; cond old; echo "  messages before $m, now $(sql 'select count(*) from messages')"; hpod old
say "persistence off"; { inst nopvc; echo "      persistence: {enabled: false}"; echo "      env: $E"; echo '      additionalEgress: [{to: [{podSelector: {matchLabels: {app: honcho-postgres}}}], ports: [{protocol: TCP, port: 5432}]}]'; } | kubectl apply --validate=strict -f - ; for n in $(seq 100); do cond nopvc 2>/dev/null | grep -q "=True" && break; sleep 2; done; cond nopvc; hpod nopvc; [ -z "$(claim nopvc)" ] && echo "  no claim"
say "logs of the worker and the API: errors"; for c in honcho deriver; do echo "  $c: $(k logs deploy/old-honcho -c $c | grep -v 'uvicorn.error - INFO' | grep -ci 'error\|traceback' || true)"; done
say "agent log about Honcho since the new image"; k exec old-0 -c hermes -- sh -c 'grep -hi honcho /opt/data/logs/agent.log | tail -6' | cut -c1-260 | sed 's/^/  /' || true
