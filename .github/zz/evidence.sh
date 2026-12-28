#!/bin/bash
# Which instances get the "spec.runtime is deprecated" warning.
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns agents
inst() { printf 'apiVersion: hermes.agent/v1\nkind: HermesInstance\nmetadata: {name: %s, namespace: agents}\nspec: %s\n' "$1" "$2"; }
B='image: {tag: v0.16.0}, storage: {persistence: {enabled: true, size: 1Gi}}'
for n in $(seq 60); do inst probe "{$B}" | kubectl create --dry-run=server -f - >/dev/null 2>/tmp/e && break; sleep 2; done
try() { inst "$2" "$3" | kubectl create --dry-run=server -o json -f - >/tmp/o 2>/tmp/w; echo "RESULT $1 | warning: $(grep -c 'spec.runtime is deprecated' /tmp/w || true) | stored spec.runtime: $(jq -c '.spec.runtime // "absent"' /tmp/o)"; }
try "no cluster defaults, spec.runtime not set" a "{$B}"
printf 'apiVersion: hermes.agent/v1\nkind: HermesClusterDefaults\nmetadata: {name: cluster}\nspec: {observability: {logging: {level: info}}}\n' | kubectl apply --validate=strict -f -
sleep 3
try "cluster defaults, spec.runtime not set    " b "{$B}"
try "cluster defaults, ffmpeg disabled         " c "{$B, runtime: {ffmpeg: {enabled: false}}}"
try "cluster defaults, extraPipPackages set    " d "{$B, runtime: {extraPipPackages: [httpx]}}"
inst e "{$B}" | kubectl create -f - 2>/dev/null; kubectl -n agents label hi e x=y 2>/tmp/w >/dev/null; echo "RESULT later update of a stored instance | warning: $(grep -c 'spec.runtime is deprecated' /tmp/w || true)"
