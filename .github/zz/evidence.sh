#!/bin/bash
# Do the default alerts and the dashboards work with a real Prometheus? One healthy instance, one in a crash loop.
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
helm repo add prom https://prometheus-community.github.io/helm-charts >/dev/null; helm repo update prom >/dev/null
helm install mon prom/kube-prometheus-stack -n mon --create-namespace --wait --timeout 8m \
  --set grafana.enabled=false,alertmanager.enabled=false,nodeExporter.enabled=false,defaultRules.create=false \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false,prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues=false,prometheus.prometheusSpec.scrapeInterval=15s >/dev/null
echo "stack: $(helm -n mon list -o json | jq -r '.[0].chart')"
# The operator looks for the Prometheus CRDs once, when it starts.
kubectl -n hermes-system rollout restart deploy/hermes-operator; kubectl -n hermes-system rollout status deploy/hermes-operator --timeout=3m | tail -1
kubectl create ns agents
inst() { cat <<YAML
---
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: $1, namespace: agents}
spec:
  image: {repository: $2, tag: "$3"}
  storage: {persistence: {enabled: true, size: 1Gi}}
  observability:
    metrics: {enabled: true, grafanaDashboard: {enabled: true}}
    serviceMonitor: {enabled: true, interval: 15s}
    prometheusRule: {enabled: true}
YAML
}
{ inst healthy ghcr.io/stubbi/hermes-agent v0.16.0; inst crashing busybox 1.37; } > /tmp/i.yaml
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/i.yaml >/tmp/o 2>&1 && break; sleep 2; done; cat /tmp/o
until kubectl -n agents get sts healthy crashing >/dev/null 2>&1; do sleep 1; done
kubectl -n agents rollout status sts/healthy --timeout=6m | tail -1; t0=$(date +%s)
echo "RESULT healthy: Ready=$(kubectl -n agents get pod healthy-0 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}') | GET 127.0.0.1:9090/metrics inside the pod: $(kubectl -n agents exec healthy-0 -c hermes -- sh -c 'curl -sS -o /dev/null -w "%{http_code}" http://127.0.0.1:9090/metrics 2>&1' 2>&1 | tail -1 | cut -c1-120)"
kubectl -n mon port-forward svc/mon-kube-prometheus-stack-prometheus 9091:9090 >/dev/null 2>&1 & pf=$!; trap 'kill $pf' EXIT; sleep 4
q() { curl -s --data-urlencode "query=$1" http://127.0.0.1:9091/api/v1/query; }
alerts() { curl -s http://127.0.0.1:9091/api/v1/alerts | jq -r '[.data.alerts[]|select(.labels.alertname|startswith("Hermes"))|"\(.labels.alertname)(\(.labels.instance // .labels.pod))=\(.state)"]|sort|unique|join(" ")'; }
echo "== rules"; curl -s http://127.0.0.1:9091/api/v1/rules | jq -r '.data.groups[].rules[]|select(.name|startswith("Hermes"))|"RULE \(.name): \(.query) for \(.duration)s"'
echo "RESULT objects: $(kubectl -n agents get servicemonitor,prometheusrule -o name | xargs)"
last=; while [ $(date +%s) -lt $((t0+${WATCH:-960})) ]; do
  l="restarts of crashing-0: $(kubectl -n agents get pod crashing-0 -o jsonpath='{.status.containerStatuses[0].restartCount}') | $(alerts)"
  [ "$l" = "$last" ] || printf '%4ds  %s\n' $(($(date +%s)-t0)) "$l"; last=$l; sleep 10; done
echo "RESULT alerts after $(($(date +%s)-t0)) s: $(alerts)"
curl -s http://127.0.0.1:9091/api/v1/rules | jq -r '.data.groups[].rules[]|select(.name|startswith("Hermes"))|"RULE \(.name) for \(.duration)s state=\(.state): \(.query)"'
echo "RESULT healthy at the end: Ready=$(kubectl -n agents get pod healthy-0 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}') restarts=$(kubectl -n agents get pod healthy-0 -o jsonpath='{.status.containerStatuses[0].restartCount}')"
echo "RESULT target: $(curl -s http://127.0.0.1:9091/api/v1/targets | jq -r '[.data.activeTargets[]|select(.labels.job=="healthy")|"\(.scrapeUrl|sub("//[^:]+";"//<pod>")) \(.health) \(.lastError|gsub("[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+";"<ip>"))"]|join("; ")')"
echo "RESULT restart rate of crashing-0: $(q 'sum by (pod) (rate(kube_pod_container_status_restarts_total{pod=~"crashing-.*"}[10m]))' | jq -r '.data.result[0].value[1]') per second"
echo "== panels, with namespace agents and instance healthy"
for d in operator instance; do kubectl -n agents get cm healthy-dashboard-$d -o json | jq -r '.data[]' | jq -r '[.. | objects | select(has("targets")) | .title as $t | .targets[] | [$t, .expr] | @tsv] | .[]' | while IFS=$'\t' read -r t e; do
  e=${e//\$namespace/agents}; e=${e//\$instance/healthy}; echo "PANEL $d | $t | series: $(q "$e" | jq -r '.data.result|length') | $(echo "$e" | grep -oE 'persistentvolumeclaim=~?"[^"]*"' || true)"; done; done
echo "RESULT kube_pod_labels series: $(q 'count(kube_pod_labels)' | jq -r '.data.result[0].value[1] // 0')"
echo "RESULT claims that match the panel: $(q "$(kubectl -n agents get cm healthy-dashboard-instance -o json | jq -r '.data[]' | grep -oE 'persistentvolumeclaim=~?\\"[^"]*\\"' | head -1 | sed 's/\\//g; s/\$instance/healthy/; s/^/kube_persistentvolumeclaim_info{namespace="agents",/; s/$/}/')" | jq -r '.data.result|length'); claims: $(kubectl -n agents get pvc -o name | xargs)"
kubectl -n agents get cm healthy-dashboard-instance -o json | jq -r '.data[]' | jq -r '.templating.list[]|select(.type=="query")|"\(.name)\t\(.query)"' | while IFS=$'\t' read -r v e; do sel=${e#label_values(}; sel=${sel%, *}; sel=${sel//\$namespace/agents}; echo "RESULT picker $v: $sel -> $(q "$sel" | jq -r '.data.result|length') series"; done
