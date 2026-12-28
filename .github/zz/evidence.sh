#!/bin/bash
# Does spec.workspace reach the agent? "fresh" has it from the start, "used" gets it after its first start (the volume then
# has the default SOUL.md of the image), "plain" never has it. Real agent image. Then: edits by the agent, a planted link,
# two HermesSelfConfig requests, a path added later, and a new pod on the same volume.
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m; kubectl create ns agents
k() { kubectl -n agents "$@"; }
inst() { cat <<YAML
---
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: $1, namespace: agents}
spec:
  image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}
  storage: {persistence: {enabled: true, size: 1Gi}}
  resources: {requests: {cpu: 100m, memory: 256Mi}}
YAML
}
WS='{"initialFiles":[{"path":"SOUL.md","content":"seeded soul"},{"path":"notes/finance/2026.md","content":"seeded note"},{"path":"notes/both.md","content":"from initialFiles"}],"initialDirs":["projects/demo"],"configMapRef":{"name":"extra"}}'
k create cm extra --from-literal=notes__both.md="from configMapRef" --from-literal=notes__ref.md="from configMapRef"
{ inst fresh; echo "  selfConfigure: {enabled: true, allowedActions: [workspaceFiles], protectedKeys: [model]}"; echo "  workspace: $WS"; inst used; inst plain; } > /tmp/i.yaml
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/i.yaml >/tmp/o 2>&1 && break; sleep 2; done; cat /tmp/o
ready() { for n in $(seq 90); do k get sts $1 >/dev/null 2>&1 && break; sleep 1; done; k rollout status sts/$1 --timeout=8m | tail -1; k wait pod/$1-0 --for=condition=Ready --timeout=5m >/dev/null; }
show() { echo "== $1: $2"; k exec $1-0 -c hermes -- sh -c 'cd /opt/data; for p in SOUL.md notes/finance/2026.md notes/both.md notes/ref.md projects/demo learned/one.md learned/two.md notes/new.md; do if [ -d $p ]; then echo "  $p | directory, owner $(stat -c %u:%g $p)"; elif [ -e $p ]; then echo "  $p | $(head -1 $p | cut -c1-60) | $(wc -l <$p) lines, owner $(stat -c %u:%g $p)"; else echo "  $p | missing"; fi; done; echo "  /etc/planted $(ls /etc/planted 2>/dev/null || echo missing)"'; }
initlog() { echo "== $1: init containers: $(k get pod $1-0 -o jsonpath='{.spec.initContainers[*].name}')"; k logs $1-0 -c init-workspace 2>/dev/null | sed 's/^/  /' || true; }
for i in fresh used plain; do ready $i & done; wait
show fresh "after the first start"; initlog fresh; show used "after the first start, no spec.workspace yet"
uid() { k get pod $1-0 -o jsonpath='{.metadata.uid}'; }; plain=$(uid plain)
echo "== fresh: the agent user edits two files and leaves a link to /etc"
k exec fresh-0 -c hermes -- /command/s6-setuidgid hermes sh -c 'cd /opt/data; echo "edited by $(id -u)" > SOUL.md; if [ -d notes ]; then echo "edited by $(id -u)" > notes/both.md; fi; ln -s /etc link; ls -l link' || true
req() { printf 'apiVersion: hermes.agent/v1\nkind: HermesSelfConfig\nmetadata: {name: %s, namespace: agents}\nspec: {instanceRef: fresh, addWorkspaceFiles: [{path: %s, content: "%s"}]}\n' $1 $2 "$3" | kubectl apply -f - >/dev/null; for n in $(seq 40); do p=$(k get hermesselfconfig $1 -o jsonpath='{.status.phase}'); [ -n "$p" ] && [ "$p" != Pending ] && break; sleep 0.5; done; echo "  $1 $2: $p $(k get hermesselfconfig $1 -o jsonpath='{.status.denyReason}')"; }
echo "== fresh: requests"; req one learned/one.md "from request one"; req two learned/two.md "from request two"; req out ../../etc/planted x
k patch hi fresh --type=json -p '[{"op":"add","path":"/spec/workspace/initialFiles/-","value":{"path":"notes/new.md","content":"added later"}},{"op":"add","path":"/spec/workspace/initialFiles/-","value":{"path":"link/planted","content":"x"}},{"op":"add","path":"/spec/workspace/initialFiles/-","value":{"path":"a/../../etc/planted","content":"x"}}]'
k patch hi used --type=merge -p "{\"spec\":{\"workspace\":$WS}}"
sleep 15; echo "== fresh: keys in the ConfigMap: $(k get cm fresh-workspace -o json | jq -r '.data|keys|join(" ")')"
k delete pod fresh-0 >/dev/null; for i in fresh used; do ready $i & done; wait; sleep 5
show fresh "after a restart on the same volume"; initlog fresh; show used "after spec.workspace was added"; initlog used
echo "== plain: init containers: \"$(k get pod plain-0 -o jsonpath='{.spec.initContainers[*].name}')\", $([ "$(uid plain)" = "$plain" ] && echo same pod || echo NEW POD), statefulset generation $(k get sts plain -o jsonpath='{.metadata.generation}')"
for i in fresh used plain; do echo "RESULT $i: ready=$(k get sts $i -o jsonpath='{.status.readyReplicas}') restarts=$(k get pod $i-0 -o jsonpath='{.status.containerStatuses[0].restartCount}') qos=$(k get pod $i-0 -o jsonpath='{.status.qosClass}')"; done
