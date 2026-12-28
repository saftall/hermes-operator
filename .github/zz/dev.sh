#!/bin/bash
set -uo pipefail
go vet ./internal/resources/ ./api/... ./test/e2e/ || exit 1
go test ./internal/resources/ ./api/... 2>&1 | tail -30; g=${PIPESTATUS[0]}
go test ./internal/resources/ -run TestBuildNetworkPolicy_ScrapeRule -v | grep -E '^ *---'
go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.12.2 2>&1 | tail -2; $(go env GOPATH)/bin/golangci-lint run ./internal/resources/... ./test/e2e/... ./api/... ; l=$?
echo "RESULT green=$g lint=$l"; [ $g = 0 ] && [ $l = 0 ]
