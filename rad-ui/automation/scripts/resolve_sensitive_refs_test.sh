#!/usr/bin/env bash
# Tests for resolve_sensitive_refs.sh: a sensitive variable published BY
# REFERENCE is read from Secret Manager into the build's local tfvars, only
# from the deployment's own secret, never printed, and an old deployment with
# no references is left alone. gcloud and gsutil are stubs driven by files, so
# nothing here reaches GCP. Run: ./resolve_sensitive_refs_test.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESOLVE="$SCRIPT_DIR/resolve_sensitive_refs.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

failures=0
check() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "  ✅ $label"
  else
    echo "  ❌ $label — expected '$expected', got '$actual'"
    failures=$((failures + 1))
  fi
}

# gsutil stub: `cp <src> <dst>` copies $STUB_DIR/refs.json when it exists.
cat > "$TMP_DIR/gsutil" <<'EOF'
#!/usr/bin/env bash
dst="${@: -1}"
[ -f "$STUB_DIR/refs.json" ] || exit 1
cp "$STUB_DIR/refs.json" "$dst"
EOF
# gcloud stub: `secrets versions access <v> --secret=<id> ...` prints
# $STUB_DIR/secrets/<id> raw, or fails when there is no such file.
cat > "$TMP_DIR/gcloud" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_DIR/gcloud_calls"
for a in "$@"; do case "$a" in --secret=*) id="${a#--secret=}" ;; esac; done
[ -f "$STUB_DIR/secrets/$id" ] || { echo "NOT_FOUND: $id" >&2; exit 1; }
cat "$STUB_DIR/secrets/$id"
EOF
chmod +x "$TMP_DIR/gsutil" "$TMP_DIR/gcloud"

DEP="c41f0a9e"
OWN="deployment-var-$DEP-github_token"
# A fixture, not a credential.
VALUE='ghp_fixture "quoted" \ value'

# setup <tfvars-json> [refs-json]  -> fresh module dir + stub state
setup() {
  rm -rf "$TMP_DIR/mod" "$TMP_DIR/stub"
  mkdir -p "$TMP_DIR/mod" "$TMP_DIR/stub/secrets"
  printf '%s' "$1" > "$TMP_DIR/mod/terraform.tfvars.json"
  [ -n "${2:-}" ] && printf '%s' "$2" > "$TMP_DIR/stub/refs.json"
  printf '%s' "$VALUE" > "$TMP_DIR/stub/secrets/$OWN"
  : > "$TMP_DIR/stub/gcloud_calls"
}
run() {
  OUT=$(cd "$TMP_DIR/mod" && PATH="$TMP_DIR:$PATH" STUB_DIR="$TMP_DIR/stub" \
    PROJECT_ID="tec-rad-ui-test" DEPLOYMENT_ID="$DEP" FILES_PATH="gs://b/deployments/M/$DEP/files" \
    bash "$RESOLVE" "$@" 2>&1)
  RC=$?
}
tf() { jq -r "$1" "$TMP_DIR/mod/terraform.tfvars.json"; }
ref() { printf '{"github_token":"projects/tec-rad-ui-test/secrets/%s/versions/latest"}' "$1"; }

echo "resolve_sensitive_refs.sh"

setup '{"region":"r","github_token":""}' "$(ref "$OWN")"
run
check "a referenced blank is filled from the deployment's own secret" "0|$VALUE" "$RC|$(tf .github_token)"
check "other variables untouched" "r" "$(tf .region)"
check "the value is never printed" "no" "$(printf '%s' "$OUT" | grep -qF 'ghp_fixture' && echo yes || echo no)"
check "the name is" "yes" "$(printf '%s' "$OUT" | grep -q 'github_token resolved' && echo yes || echo no)"

setup '{"region":"r","github_token":"carried-value"}'
run
check "no sidecar (old deployment): nothing read, nothing changed" "0|carried-value|0" \
  "$RC|$(tf .github_token)|$(wc -l < "$TMP_DIR/stub/gcloud_calls" | tr -d ' ')"

setup '{"github_token":"carried-value"}' '{}'
run
check "an empty sidecar (old-path payload): nothing changed" "0|carried-value" "$RC|$(tf .github_token)"

setup '{"github_token":"carried-value"}' "$(ref "$OWN")"
run
check "a value the file already carries wins over the reference" "0|carried-value" "$RC|$(tf .github_token)"

setup '{}' "$(ref "$OWN")"
run
check "a referenced key the file lacks is added" "0|$VALUE" "$RC|$(tf .github_token)"

for bad in "stripe-secret-key" "deployment-var-f00dbeef-github_token" "deployment-var-$DEP-db_password"; do
  setup '{"github_token":""}' "$(ref "$bad")"
  run
  check "refuses a reference to $bad, reading nothing" "1|0|" \
    "$RC|$(wc -l < "$TMP_DIR/stub/gcloud_calls" | tr -d ' ')|$(tf .github_token)"
done

setup '{"github_token":""}' '{"github_token":"projects/other-project/secrets/'"$OWN"'/versions/latest"}'
run
check "refuses a secret in another project" "1" "$RC"

setup '{"github_token":""}' "$(ref "$OWN")"
rm -f "$TMP_DIR/stub/secrets/$OWN"
run
check "create/update FAIL CLOSED when the secret is gone" "1" "$RC"
run --best-effort
check "destroy proceeds with the blank when the secret is gone" "0|" "$RC|$(tf .github_token)"

setup '{"github_token":""}' "$(ref "$OWN")"
: > "$TMP_DIR/stub/secrets/$OWN"
run
check "an empty secret fails closed" "1" "$RC"

setup '{"github_token":""}' '["github_token"]'
run
check "a malformed sidecar fails closed" "1" "$RC"

setup '{"github_token":""}' "$(ref "$OWN")"
OUT=$(cd "$TMP_DIR/mod" && PATH="$TMP_DIR:$PATH" STUB_DIR="$TMP_DIR/stub" PROJECT_ID="" DEPLOYMENT_ID="$DEP" \
  FILES_PATH="gs://b" bash "$RESOLVE" 2>&1); RC=$?
check "a missing PROJECT_ID fails closed" "1" "$RC"

if [ "$failures" -gt 0 ]; then
  echo "❌ $failures check(s) failed"
  exit 1
fi
echo "✅ all checks passed"
