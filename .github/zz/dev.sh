#!/bin/bash
set -uo pipefail
go vet ./internal/webhook/ ./api/... || exit 1
go test ./internal/webhook/ ./api/... 2>&1 | tail -20; g=${PIPESTATUS[0]}
T=TestApplyClusterDefaults_NetworkPolicyPrecedence; go test ./internal/webhook/ -run $T -v | grep -E '^ *---'
sed -i 's/{hcd.Spec.Security.NetworkPolicy, hcd.Spec.Networking.NetworkPolicy}/{hcd.Spec.Security.NetworkPolicy}/' internal/webhook/webhook_hermesinstance_default.go; git diff --stat
echo "== red: as on main"; go test ./internal/webhook/ -run $T -v | grep -E '^ *---'; r=${PIPESTATUS[0]}
echo "RESULT green=$g red=$r"; [ $g = 0 ] && [ $r != 0 ]
