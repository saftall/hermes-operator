#!/bin/bash
# HermesClusterDefaults with the NetworkPolicy switched off in one or the other place: what a new and an existing instance get.
# The image tag of the defaults is the marker: a server-side dry run shows when the webhook uses the new defaults.
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m; kubectl create ns agents
inst() { printf 'apiVersion: hermes.agent/v1\nkind: HermesInstance\nmetadata: {name: %s, namespace: agents}\nspec: %s\n' "$1" "$2" | kubectl create -f - "${@:3}"; }
hcd() { # <marker> <spec without image>
  jq -n --argjson s "$2" --arg t "$1" '{apiVersion:"hermes.agent/v1",kind:"HermesClusterDefaults",metadata:{name:"cluster"},spec:($s+{image:{repository:"ghcr.io/stubbi/hermes-agent",tag:$t}})}' > /tmp/h
  for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/h >/dev/null 2>/tmp/e && break; [ $n = 60 ] && { cat /tmp/e; exit 1; }; sleep 1; done
  for n in $(seq 60); do [ "$(inst probe '{}' --dry-run=server -o json 2>/dev/null | jq -r .spec.image.tag)" = "$1" ] && return; sleep 1; done; echo "defaults $1 never reached the webhook"; exit 1; }
check() { for n in $(seq 60); do kubectl -n agents get sts $1 >/dev/null 2>&1 && break; [ $n = 60 ] && exit 1; sleep 1; done; sleep 1
  echo "RESULT $1 (image tag $(kubectl -n agents get hi $1 -o json | jq -r .spec.image.tag)): defaults $2 | instance $3 | stored: $(kubectl -n agents get hi $1 -o json | jq -c '.spec.security.networkPolicy // {}') | NetworkPolicy: $(kubectl -n agents get netpol $1 -o json 2>/dev/null | jq -r '"yes, egress ports " + ([.spec.egress[]?.ports[]?.port]|unique|tostring)' || true)"; }
run() { hcd "v-$1" "$2"; inst "$1" "$3" >/dev/null; check "$1" "$2" "$3"; }
run a '{"networking":{"networkPolicy":{"enabled":false}}}' '{}'
run b '{"security":{"networkPolicy":{"enabled":false}}}' '{}'
run c '{"security":{"networkPolicy":{"enabled":true}},"networking":{"networkPolicy":{"enabled":false}}}' '{}'
run d '{"networking":{"networkPolicy":{"enabled":false}}}' '{"security":{"networkPolicy":{"enabled":true}}}'
run e '{"networking":{"networkPolicy":{"allowDNS":false,"egressPolicy":"Allowlist"}}}' '{}'
# An instance that exists already: when does the default reach it?
hcd v-old '{}'; inst old '{}' >/dev/null; check old '{}' '{}'
hcd v-new '{"networking":{"networkPolicy":{"enabled":false}}}'; sleep 5; check old 'changed to networking.networkPolicy.enabled=false' 'not touched'
kubectl -n agents annotate hi old touched=1 >/dev/null; sleep 5; check old 'the same' 'annotated'
# egressPolicy has no schema default, so nothing is stored for it.
for place in networking security; do
  hcd "v-open-$place" '{}'; inst "old-$place" '{}' >/dev/null; check "old-$place" '{}' '{}'
  hcd "v-list-$place" "{\"$place\":{\"networkPolicy\":{\"egressPolicy\":\"Allowlist\"}}}"; sleep 5; check "old-$place" "changed to $place.networkPolicy.egressPolicy=Allowlist" 'not touched'
  kubectl -n agents annotate hi "old-$place" touched=1 >/dev/null; sleep 5; check "old-$place" 'the same' 'annotated'
done
