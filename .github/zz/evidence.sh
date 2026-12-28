#!/bin/bash
# What becomes of self-config requests when the operator restarts while it works on them?
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns agents
node=$(docker ps --format '{{.Names}}' | grep control-plane | head -1); n=20
restarts() { kubectl -n hermes-system get pods -l app.kubernetes.io/name=hermes-operator -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}'; }
inst() { for i in $(seq $n); do printf -- '---\napiVersion: hermes.agent/v1\nkind: HermesInstance\nmetadata: {name: r%s-%s, namespace: agents}\nspec:\n  suspended: true\n  image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}\n  storage: {persistence: {enabled: true, size: 1Gi}}\n  selfConfigure: {enabled: true, protectedKeys: [image], allowedActions: [envVars]}\n' $1 $i; done; }
reqs() { for i in $(seq $n); do printf -- '---\napiVersion: hermes.agent/v1\nkind: HermesSelfConfig\nmetadata: {name: r%s-%s, namespace: agents}\nspec: {instanceRef: r%s-%s, addEnvVars: [{name: REQUESTED, value: "1"}]}\n' $1 $i $1 $i; done; }
retry() { for k in $(seq 60); do "$@" >/tmp/o 2>&1 && return 0; sleep 2; done; cat /tmp/o; return 1; }
for r in 1 2 3 4; do
  inst $r > /tmp/i.yaml; reqs $r > /tmp/r.yaml
  retry kubectl apply -f /tmp/i.yaml
  for k in $(seq 60); do [ "$(kubectl -n agents get sts -o name | grep -c "/r$r-")" = $n ] && break; sleep 1; done
  b=$(restarts); retry kubectl apply -f /tmp/r.yaml; docker exec $node pkill -KILL -x manager
  for k in $(seq 200); do [ "$(restarts)" -gt "$b" ] && break; sleep 1; done
  for k in $(seq 60); do kubectl -n agents get hermesselfconfig -o json > /tmp/s.json; [ "$(jq --arg p "r$r-" '[.items[]|select((.metadata.name|startswith($p)) and (.status.phase//""|IN("Applied","Denied")))]|length' /tmp/s.json)" = $n ] && break; sleep 1; done
  echo "RESULT kill $r: $(jq -r --arg p "r$r-" '[.items[]|select(.metadata.name|startswith($p))|.status.phase//"none"]|group_by(.)|map("\(.[0])=\(length)")|join(" ")' /tmp/s.json); instances with the variable: $(kubectl -n agents get hi -o json | jq --arg p "r$r-" '[.items[]|select((.metadata.name|startswith($p)) and any(.spec.env[]?;.name=="REQUESTED"))]|length') of $n"
done
sleep 60; kubectl -n agents get hermesselfconfig -o json > /tmp/s.json
echo "RESULT a minute later: $(jq -r '[.items[]|.status.phase//"none"]|group_by(.)|map("\(.[0])=\(length)")|join(" ")' /tmp/s.json)"
jq -r '.items[]|select(.status.phase=="Denied")|.status.denyReason' /tmp/s.json | sed -E 's/r[0-9]+-[0-9]+/<name>/g; s/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ip>/g' | sort | uniq -c | sed 's/^/RESULT reason: /'
