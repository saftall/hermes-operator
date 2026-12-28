#!/bin/bash
set -uo pipefail
go vet ./internal/resources/ ./internal/webhook/ ./internal/controller/ ./api/... ./test/e2e/ || exit 1
go test ./internal/resources/ ./internal/webhook/ ./api/... 2>&1 | tail -40; g=${PIPESTATUS[0]}
go test ./internal/resources/ ./internal/webhook/ -run 'Honcho' -v | grep -E '^ *---'
# strict decoding of the examples against the new CRDs happens in the CI job; here only the red runs
sed -i 's|Path: "/health",|Path: "/healthz",|; s/if BoolValueOrDefault(h.Persistence.Enabled, true) {/if true {/; s/ || (tag == "0.1.0" \&\& repo == honchoDefaultRepository)//' internal/resources/honcho.go
sed -i 's/if !honchoDatabaseSet(/if false \&\& !honchoDatabaseSet(/' internal/webhook/webhook_hermesinstance_validate.go; git diff --stat
echo "== red: probe path, claim, old tag and warning as on main"; go test ./internal/resources/ ./internal/webhook/ -run Honcho -v | grep -E '^ *--- FAIL'; r=${PIPESTATUS[0]}
echo "RESULT green=$g red=$r"; [ $g = 0 ] && [ $r != 0 ]
