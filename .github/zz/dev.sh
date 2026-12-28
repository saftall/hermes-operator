#!/bin/bash
set -uo pipefail
go vet ./internal/webhook/ ./internal/resources/ ./api/... || exit 1
echo "== green"; go test ./internal/webhook/ ./internal/resources/ ./api/... 2>&1 | tail -30; g=${PIPESTATUS[0]}
go test ./internal/webhook/ -run TestValidator_AutoscalerWarns -v | grep -E '^ *---'
sed -i 's/ && limit > 1 {/ \&\& limit > 1000 {/' internal/webhook/webhook_hermesinstance_validate.go; git diff --stat
echo "== red: no warning"; go test ./internal/webhook/ -run TestValidator_AutoscalerWarns -v 2>&1 | grep -E '^( *--- |ok|FAIL)'; r=${PIPESTATUS[0]}
echo "RESULT green=$g red=$r"; [ $g = 0 ] && [ $r != 0 ]
