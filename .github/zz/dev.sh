#!/bin/bash
# green with the fallback, red without it
set -uo pipefail
T=TestAutoUpdateChecksTheDefaultRepository
go vet ./internal/controller/ && go test ./internal/controller/ -run "$T" -v 2>&1 | grep -E '^ *---|^ok|^FAIL|Error' ; g=${PIPESTATUS[0]}
python3 - <<'P'
p='internal/controller/autoupdate.go'; s=open(p).read()
a='\tif repo == "" {\n\t\trepo = resources.DefaultAgentRepository\n\t}\n'; assert s.count(a)==1; open(p,'w').write(s.replace(a,''))
P
go test ./internal/controller/ -run "$T" -v 2>&1 | grep -E '^ *---|^ok|^FAIL|expected|actual'; r=${PIPESTATUS[0]}
echo "RESULT green=$g red=$r"; [ $g = 0 ] && [ $r != 0 ]
