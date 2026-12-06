#!/bin/bash
set -euo pipefail

echo "=== Running StOck Language Test Suites (.st) ==="
./stock test

echo ""
echo "=== Running StOck Language Test Suites (.star Bytecode Archives) ==="
./stock test --star
