#!/bin/bash
# One instance with a Telegram allowlist and Signal. Ask the running agent which channels are on and who is let in.
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns agents
kubectl -n agents create secret generic tg --from-literal=token=123456789:AAF0qk3ZxW8vT5rN2mJ7hG4dS6bL9cYpQ1e
kubectl -n agents create secret generic sig --from-literal=phoneNumber=+15551234567 --from-literal=authToken=unused
cat > /tmp/inst.yaml <<'YAML'
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: channels, namespace: agents}
spec:
  image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}
  storage: {persistence: {enabled: true, size: 1Gi}}
  gateways:
    telegram: {enabled: true, botTokenSecretRef: {name: tg, key: token}, allowedUserIDs: [42]}
    signal: {enabled: true, phoneNumberSecretRef: {name: sig, key: phoneNumber}, authTokenSecretRef: {name: sig, key: authToken}}
  env: [{name: SIGNAL_HTTP_URL, value: "http://signal-cli.agents.svc:8080"}]
YAML
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/inst.yaml 2>/tmp/e && break; sleep 2; done
until kubectl -n agents get pod channels-0 >/dev/null 2>&1; do sleep 1; done
kubectl -n agents wait pod channels-0 --for=jsonpath='{.status.containerStatuses[0].state.running}' --timeout=6m; sleep 20
echo "env rendered by the operator:"; kubectl -n agents get sts channels -o json | jq -r '.spec.template.spec.containers[0].env[]|select(.name|test("TELEGRAM|SIGNAL"))|"  \(.name) = \(.value // ("from Secret " + .valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key))"'
cat > /tmp/ask.py <<'PY'
import sys, logging
logging.disable(logging.CRITICAL); sys.path.insert(0, "/opt/hermes")
from gateway.run import GatewayRunner
from gateway.config import Platform, load_gateway_config
from gateway.session import SessionSource
from gateway.pairing import PairingStore
c = load_gateway_config(); on = sorted(p.value for p in c.get_connected_platforms() if p.value != "api_server")
r = object.__new__(GatewayRunner); r.pairing_store = PairingStore(); r.adapters = {}; r.config = c
ok = lambda u: r._is_user_authorized(SessionSource(platform=Platform.TELEGRAM, chat_id=u, chat_type="dm", user_id=u))
print("RESULT channels on: %s | Telegram user 42 (listed) let in: %s | user 7 (not listed) let in: %s" % (on, ok("42"), ok("7")))
PY
kubectl -n agents exec -i channels-0 -c hermes -- sh -c 'cat > /tmp/ask.py; for p in /opt/hermes/.venv/bin/python /opt/hermes/venv/bin/python; do [ -x $p ] && exec $p /tmp/ask.py; done' < /tmp/ask.py
echo "allowlist warning in the agent's log: $(kubectl -n agents logs channels-0 -c hermes | grep -c 'No user allowlists configured' || true)"
