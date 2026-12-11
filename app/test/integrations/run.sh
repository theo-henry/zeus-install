#!/bin/bash
# Tests of Zeus integrations (docs/integrations.md). Only stand-ins: no real tenant, no real account.
#
# Usage: app/test/integrations/run.sh unit | e2e
#   unit  The broker parts without the app (main.swift): the registry and its MAC, grants, caller authentication against
#         fake process tables, tickets, the sign-in checks, the JQL builder, ADF to text, the output bounds, the errors.
#   e2e   The debug app with a temporary home folder, a test keychain, the Atlassian stand-in (atlassian-standin.py),
#         and the stub launcher (stubs/zeus): connect, grant, call, and cite, and every refusal (e2e.sh).
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$TEST_DIR/../.." && pwd)"
PART="${1:-unit}"

case "$PART" in
  unit)
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-integrations-unit.XXXXXX")"
    trap 'rm -rf "$WORK"' EXIT
    sources=()
    for file in IntegrationSupport IntegrationRegistry IntegrationKeychain IntegrationAuth AtlassianBinding IntegrationHTTP \
      IntegrationOAuth IntegrationPolicy IntegrationConnections IntegrationBroker IntegrationService \
      MicrosoftBinding MicrosoftGraph IntegrationFileText; do
      sources+=("$APP_DIR/Sources/Zeus/Integrations/$file.swift")
    done
    if ! swiftc "${sources[@]}" "$TEST_DIR/unit/main.swift" -o "$WORK/unit" 2>"$WORK/build.log"; then
      grep -E "error" "$WORK/build.log" | head -40
      exit 1
    fi
    "$WORK/unit"
    ;;
  e2e)
    exec "$TEST_DIR/e2e.sh"
    ;;
  *)
    echo "Usage: $0 unit | e2e" >&2
    exit 2
    ;;
esac
