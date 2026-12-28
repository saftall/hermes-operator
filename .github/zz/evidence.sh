#!/bin/bash
# Which scrape target does Prometheus get from an instance, and does HermesMetricsDown follow it? Four instances, all with the
# NetworkPolicy on and the namespace of Prometheus listed: no sidecar, an exporter, a sidecar that does not listen on its
# metrics port, and an exporter with the ServiceMonitor off (its port must stay closed).
set -euo pipefail
kubectl -n hermes-system wait deploy --all --for=condition=Available --timeout=3m
helm repo add prom https://prometheus-community.github.io/helm-charts >/dev/null; helm repo update prom >/dev/null
helm install mon prom/kube-prometheus-stack -n mon --create-namespace --wait --timeout 8m \
  --set grafana.enabled=false,alertmanager.enabled=false,nodeExporter.enabled=false,kubeStateMetrics.enabled=false,defaultRules.create=false \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false,prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues=false,prometheus.prometheusSpec.scrapeInterval=15s >/dev/null
echo "stack: $(helm -n mon list -o json | jq -r '.[0].chart')"
kubectl -n hermes-system rollout restart deploy/hermes-operator; kubectl -n hermes-system rollout status deploy/hermes-operator --timeout=3m | tail -1
kubectl create ns agents
inst() { cat <<YAML
---
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: $1, namespace: agents}
spec:
  image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}
  storage: {persistence: {enabled: true, size: 1Gi}}
  security: {networkPolicy: {enabled: true, allowedIngressNamespaces: [mon]}}
  observability:
    metrics: {enabled: true}
    serviceMonitor: {enabled: $2, interval: 15s}
    prometheusRule: {enabled: true}
YAML
}
side() { cat <<'YAML'
  sidecars:
  - name: exporter
    image: quay.io/prometheus/node-exporter:v1.9.1
    args: ["--web.listen-address=:9090"]
    ports: [{name: metrics, containerPort: 9090}]
    securityContext: {runAsUser: 65534, runAsNonRoot: true, allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
}
silent() { cat <<'YAML'
  sidecars:
  - name: exporter
    image: docker.io/library/busybox:1.37
    command: [sleep, "3600"]
    ports: [{name: metrics, containerPort: 9090}]
YAML
}
{ inst plain true; inst exporter true; side; inst silent true; silent; inst monitor-off false; side; } > /tmp/i.yaml
for n in $(seq 60); do kubectl apply --validate=strict -f /tmp/i.yaml >/tmp/o 2>&1 && break; sleep 2; done; cat /tmp/o
until kubectl -n agents get sts plain exporter silent monitor-off >/dev/null 2>&1; do sleep 1; done
for s in plain exporter silent monitor-off; do kubectl -n agents rollout status sts/$s --timeout=6m | tail -1; done
kubectl -n mon port-forward svc/mon-kube-prometheus-stack-prometheus 9091:9090 >/dev/null 2>&1 & pf=$!; trap 'kill $pf' EXIT
sleep ${WATCH:-400}
for s in plain exporter silent monitor-off; do
  echo "RESULT $s: container ports: $(kubectl -n agents get sts $s -o json | jq -r '[.spec.template.spec.containers[]|.name as $c|(.ports//[])[]|"\($c)/\(.name)"]|join(" ")') | service ports: $(kubectl -n agents get svc $s -o json | jq -r '[.spec.ports[]|"\(.name):\(.port)->\(.targetPort)"]|join(" ")')"
  echo "RESULT $s: ports in the EndpointSlice: $(kubectl -n agents get endpointslice -l kubernetes.io/service-name=$s -o json | jq -r '[.items[].ports[]?|"\(.name):\(.port)"]|join(" ")')"
  echo "RESULT $s: scrape targets: $(curl -s http://127.0.0.1:9091/api/v1/targets?state=active | jq -r --arg s $s '[.data.activeTargets[]|select(.labels.job==$s)|"\(.health) \(.lastError|gsub("[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+";"<ip>"))"]|if length==0 then "none" else join("; ") end')"
  echo "RESULT $s: up{job=\"$s\"}: $(curl -s --data-urlencode "query=up{job=\"$s\"}" http://127.0.0.1:9091/api/v1/query | jq -r '.data.result|if length==0 then "no data" else .[0].value[1] end')"
done
echo "RESULT objects: $(kubectl -n agents get servicemonitor,prometheusrule -o name | xargs)"
curl -s http://127.0.0.1:9091/api/v1/rules | jq -r '.data.groups[].rules[]|select(.name=="HermesMetricsDown")|"RULE \(.name): \(.query) state=\(.state)"'
for s in plain exporter silent monitor-off; do echo "RESULT $s: network policy ports: $(kubectl -n agents get netpol $s -o json | jq -c '[.spec.ingress[]|{from:[.from[]|(.namespaceSelector.matchLabels // .namespaceSelector.matchExpressions[0].values)],ports:[.ports[].port]}]')"; done
P=$(kubectl -n mon get pod -l app.kubernetes.io/name=prometheus -o name | head -1)
for s in exporter silent monitor-off; do ip=$(kubectl -n agents get pod $s-0 -o jsonpath='{.status.podIP}'); echo "RESULT $s: GET /metrics from the pod of Prometheus: $(kubectl -n mon exec $P -c prometheus -- wget -T 4 -qO- http://$ip:9090/metrics 2>&1 | grep -E 'node_exporter_build_info|refused|timed out' | grep -v '^#' | head -1 | sed "s/$ip/<ip>/" | cut -c1-90)"; done
