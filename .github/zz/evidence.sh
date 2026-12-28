#!/bin/bash
# Can a chart install serve the operator's metrics?
set -euo pipefail
N=hermes-system; kubectl -n $N wait deploy --all --for=condition=Available --timeout=3m
kubectl create ns mon; kubectl -n mon create sa reader; kubectl -n mon create sa stranger
kubectl -n mon run curl --image=curlimages/curl:8.11.0 --command -- sleep 900 >/dev/null; kubectl -n mon wait pod curl --for=condition=Ready --timeout=2m >/dev/null
ip() { kubectl -n $N get pod -l app.kubernetes.io/name=hermes-operator -o jsonpath='{.items[0].status.podIP}'; }
get() { kubectl -n mon exec curl -- curl -sk -m 8 -o /tmp/m -w '%{http_code}' ${2:+-H "Authorization: Bearer $2"} "$1" 2>/dev/null || echo " (curl exit $?)"; }
args() { kubectl -n $N get deploy hermes-operator -o jsonpath='{.spec.template.spec.containers[0].args}'; }
echo "RESULT default install | args $(args) | declared ports $(kubectl -n $N get deploy hermes-operator -o jsonpath='{.spec.template.spec.containers[0].ports[*].name}') | GET https://<pod>:8443/metrics -> $(get https://$(ip):8443/metrics)"
helm upgrade hermes-operator charts/hermes-operator -n $N --reuse-values --set metrics.enabled=true --wait --timeout 5m >/dev/null; kubectl -n $N rollout status deploy/hermes-operator --timeout=2m | tail -1
echo "RESULT metrics.enabled=true | args $(args) | services $(kubectl -n $N get svc -o name | xargs)"
U=https://hermes-operator-metrics.$N.svc:8443/metrics
kubectl -n $N get svc hermes-operator-metrics >/dev/null 2>&1 || { echo "RESULT no metrics Service in this chart"; exit 0; }
kubectl create clusterrolebinding mon-reader --clusterrole=hermes-operator-metrics-reader --serviceaccount=mon:reader >/dev/null; sleep 3
R=$(kubectl -n mon create token reader); S=$(kubectl -n mon create token stranger)
echo "RESULT without a token -> $(get $U)"; echo "RESULT token without the reader role -> $(get $U "$S")"; echo "RESULT token with the reader role -> $(get $U "$R")"
kubectl -n mon exec curl -- grep -cE '^(controller_runtime|workqueue|hermes_)' /tmp/m | sed 's/^/RESULT samples of the operator: /'
kubectl -n mon exec curl -- grep -E '^controller_runtime_active_workers' /tmp/m | head -3
helm upgrade hermes-operator charts/hermes-operator -n $N --reuse-values --set metrics.secure=false,metrics.port=8080 --wait --timeout 5m >/dev/null; kubectl -n $N rollout status deploy/hermes-operator --timeout=2m | tail -1; sleep 3
echo "RESULT metrics.secure=false, port 8080, plain HTTP without a token -> $(get http://hermes-operator-metrics.$N.svc:8080/metrics)"
