#!/bin/bash
set -o pipefail
export KUBECONFIG=$HOME/.kube/config
for n in 1 2; do make conformance-failure 2>&1 | sed "s/\x1b\[[0-9;]*m//g" | tee /tmp/o | grep -E "were done at the kill|Ran [0-9]+ of|FAIL|Expected|<int>|Timed" | sed "s/^/RESULT try $n: /"; done
