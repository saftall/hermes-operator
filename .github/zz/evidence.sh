#!/bin/bash
# What is left on the instance after two self-config requests.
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
  selfConfigure: {enabled: true, allowedActions: [skills, envVars], protectedKeys: [model]}
YAML
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/i.yaml 2>/tmp/e && break; sleep 2; done; cat /tmp/e
req() { printf 'apiVersion: hermes.agent/v1\nkind: HermesSelfConfig\nmetadata: {name: %s, namespace: agents}\nspec: {instanceRef: demo, %s}\n' "$1" "$2" | kubectl apply --validate=strict -f - >/dev/null
  for n in $(seq 60); do p=$(kubectl -n agents get hermesselfconfig $1 -o jsonpath='{.status.phase}'); [ -n "$p" ] && break; sleep 0.5; done
  echo "RESULT request $1 {$2} -> $p $(kubectl -n agents get hermesselfconfig $1 -o jsonpath='{.status.denyReason}') | instance now: skills=$(kubectl -n agents get hi demo -o json | jq -c '[.spec.skills[]?.source]') env=$(kubectl -n agents get hi demo -o json | jq -c '[.spec.env[]?|.name+"="+(.value//"(ref)")]')"; }
req first  'addSkills: [{source: "git+https://example.test/one"}], addEnvVars: [{name: TZ, value: UTC}]'
req second 'addEnvVars: [{name: LANG, value: C}]'
req third  'addEnvVars: [{name: TZ, value: Europe/Paris}]'
kubectl -n agents get hermesselfconfig -o json | jq -r '.items[]|"RESULT status of \(.metadata.name): \(.status.phase), appliedFields \(.status.appliedFields)"'
sleep 5; echo "RESULT variables in the pod template: $(kubectl -n agents get sts demo -o json | jq -c '[.spec.template.spec.containers[0].env[]|select(.name=="TZ" or .name=="LANG")|.name+"="+.value]')"
