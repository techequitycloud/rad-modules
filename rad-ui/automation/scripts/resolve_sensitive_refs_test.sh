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
# $STUB_DIR/gsutil_err, when present, is printed to stderr with exit 1 (a
# 403/503/timeout); with no refs.json it says what real gsutil says for a
# missing object.
cat > "$TMP_DIR/gsutil" <<'EOF'
#!/usr/bin/env bash
dst="${@: -1}"
if [ -f "$STUB_DIR/gsutil_err" ]; then cat "$STUB_DIR/gsutil_err" >&2; exit 1; fi
[ -f "$STUB_DIR/refs.json" ] || { echo "CommandException: No URLs matched: gs://b/x/sensitive-refs.json" >&2; exit 1; }
cp "$STUB_DIR/refs.json" "$dst"
EOF
# gcloud stub: `secrets versions access <v> --secret=<id> ...` prints
# $STUB_DIR/secrets/<id> raw, or fails when there is no such file.
# `secrets describe <id> ...` prints $STUB_DIR/meta/<id> (or a secret with no
# annotations) when the secret exists.
cat > "$TMP_DIR/gcloud" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_DIR/gcloud_calls"
if [ "$2" = "describe" ]; then
  id="$3"
  [ -f "$STUB_DIR/secrets/$id" ] || { echo "NOT_FOUND: $id" >&2; exit 1; }
  if [ -f "$STUB_DIR/meta/$id" ]; then cat "$STUB_DIR/meta/$id"; else echo '{"name":"x"}'; fi
  exit 0
fi
echo "$*" >> "$STUB_DIR/access_calls"
if [ -f "$STUB_DIR/gcloud_err" ]; then cat "$STUB_DIR/gcloud_err" >&2; exit 1; fi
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
  mkdir -p "$TMP_DIR/mod" "$TMP_DIR/stub/secrets" "$TMP_DIR/stub/meta"
  printf '%s' "$1" > "$TMP_DIR/mod/terraform.tfvars.json"
  [ -n "${2:-}" ] && printf '%s' "$2" > "$TMP_DIR/stub/refs.json"
  printf '%s' "$VALUE" > "$TMP_DIR/stub/secrets/$OWN"
  : > "$TMP_DIR/stub/gcloud_calls"
  : > "$TMP_DIR/stub/access_calls"
}
run() {
  OUT=$(cd "$TMP_DIR/mod" && PATH="$TMP_DIR:$PATH" STUB_DIR="$TMP_DIR/stub" \
    PROJECT_ID="tec-rad-ui-test" DEPLOYMENT_ID="${RUN_DEP:-$DEP}" FILES_PATH="gs://b/deployments/M/$DEP/files" \
    bash "$RESOLVE" "$@" 2>&1)
  RC=$?
}
accesses() { wc -l < "$TMP_DIR/stub/access_calls" | tr -d ' '; }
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
check "  ...and says so loudly" "yes" "$(printf '%s' "$OUT" | grep -q RAD_SENSITIVE_REFS_MISSING && echo yes || echo no)"

# Decision 2026-12-17: the webapp keeps the secrets until a destroy SUCCEEDS.
# A destroy that FAILED is retried from the same bucket files. Simulate it
# for real: the first attempt cannot read the secret (Secret Manager 503) and
# the destroy goes ahead blank -- that destroy fails in Terraform, so the
# webapp keeps the secret -- and the retry, with the secret readable again,
# gets the real value.
setup '{"github_token":""}' "$(ref "$OWN")"
echo "ERROR: (gcloud.secrets.versions.access) UNAVAILABLE: 503 backend error" > "$TMP_DIR/stub/gcloud_err"
run --best-effort
check "destroy attempt 1 (secret unreadable): goes ahead blank, warned" "0||yes" \
  "$RC|$(tf .github_token)|$(printf '%s' "$OUT" | grep -q 'RAD_SENSITIVE_REFS_MISSING: SECRET_UNREADABLE' && echo yes || echo no)"
rm -f "$TMP_DIR/stub/gcloud_err"
printf '{"github_token":""}' > "$TMP_DIR/mod/terraform.tfvars.json"   # the retry re-downloads the blank file
run --best-effort
check "destroy RETRY (secret kept by the webapp): the real value" "0|$VALUE" "$RC|$(tf .github_token)"
check "  ...with no missing-secret warning" "no" "$(printf '%s' "$OUT" | grep -q RAD_SENSITIVE_REFS_MISSING && echo yes || echo no)"

# ── Reading the sidecar: only a genuine not-found means "nothing to do" ───────
for not_found in "CommandException: No URLs matched: gs://b/f/sensitive-refs.json" \
                 "NotFoundException: 404 gs://b/f/sensitive-refs.json does not exist."; do
  setup '{"github_token":""}'
  printf '%s\n' "$not_found" > "$TMP_DIR/stub/gsutil_err"
  run
  check "sidecar not found (${not_found%%:*}): nothing to do" "0|0" "$RC|$(accesses)"
done
for err in "AccessDeniedException: 403 build-sa does not have storage.objects.get access" \
           "ServiceException: 503 Service Unavailable" \
           "BucketNotFoundException: 404 gs://b bucket does not exist." \
           "Timeout: read operation timed out"; do
  setup '{"github_token":""}' "$(ref "$OWN")"
  printf '%s\n' "$err" > "$TMP_DIR/stub/gsutil_err"
  run
  check "create/update FAIL CLOSED on '${err%%:*}' reading the sidecar (never 'no sidecar')" "1||yes" \
    "$RC|$(tf .github_token)|$(printf '%s' "$OUT" | grep -q 'RAD_SENSITIVE_REFS_FAILED: REFS_UNREADABLE: ' && echo yes || echo no)"
  run --best-effort
  check "  ...a destroy warns and goes ahead" "0|yes" "$RC|$(printf '%s' "$OUT" | grep -q 'RAD_SENSITIVE_REFS_MISSING: REFS_UNREADABLE' && echo yes || echo no)"
done

# ── Error lines carry a CODE and a fix ───────────────────────────────────────
setup '{"github_token":""}' "$(ref "$OWN")"
echo "ERROR: (gcloud.secrets.versions.access) PERMISSION_DENIED: Permission 'secretmanager.versions.access' denied" > "$TMP_DIR/stub/gcloud_err"
run
check "PERMISSION_DENIED: coded, with the deploy-order hint" "1|yes" \
  "$RC|$(printf '%s' "$OUT" | grep -q 'RAD_SENSITIVE_REFS_FAILED: PERMISSION_DENIED: .*deploy-order step 2' && echo yes || echo no)"
setup '{"github_token":""}' '{"github_token":"projects/tec-rad-ui-test/secrets/stripe-secret-key/versions/latest"}'
run
check "an ownership refusal is coded OWNERSHIP and says not to retry" "1|yes" \
  "$RC|$(printf '%s' "$OUT" | grep -q 'RAD_SENSITIVE_REFS_FAILED: OWNERSHIP: .*do not retry' && echo yes || echo no)"

# ── Multi-line input cannot slip past a per-line match ───────────────────────
# The refs file even names the multi-line id's "own" secret exactly, so only
# the id check itself can stop it (a per-line grep let it through to gcloud).
setup '{"github_token":""}' "$(jq -cn --arg r $'projects/tec-rad-ui-test/secrets/deployment-var-c41f0a9e\n../../x-github_token/versions/latest' '{github_token: $r}')"
RUN_DEP=$'c41f0a9e\n../../x' run
check "a multi-line DEPLOYMENT_ID is refused before any Secret Manager call" "1|0" "$RC|$(wc -l < "$TMP_DIR/stub/gcloud_calls" | tr -d ' ')"
setup '{"github_token":""}' '{"github_token\n../../x":"projects/tec-rad-ui-test/secrets/deployment-var-c41f0a9e-github_token/versions/latest","github_token":"projects/tec-rad-ui-test/secrets/deployment-var-c41f0a9e-github_token/versions/latest"}'
run
check "a multi-line variable name in the refs is refused" "1|0" "$RC|$(accesses)"

# ── Value fidelity ───────────────────────────────────────────────────────────
setup '{"github_token":""}' "$(ref "$OWN")"
printf '  %s\n\n' "$VALUE" > "$TMP_DIR/stub/secrets/$OWN"
run
check "the value is trimmed as the webapp's getSecretValue trimmed it" "0|$VALUE" "$RC|$(tf .github_token)"
setup '{"github_token":""}' "$(ref "$OWN")"
printf ' \n\t' > "$TMP_DIR/stub/secrets/$OWN"
run
check "whitespace only is EMPTY (fails closed)" "1|yes" "$RC|$(printf '%s' "$OUT" | grep -q 'SECRET_EMPTY' && echo yes || echo no)"
setup '{"big":123456789012345678901234567890,"ver":1.10,"exp":1E+2,"neg":-0.0,"github_token":"","uni":"é ✓","nested":{"n":[1.50,2]}}' "$(ref "$OWN")"
run
raw="$(cat "$TMP_DIR/mod/terraform.tfvars.json")"
check "other numbers keep their exact literals (jq 1.6 would not)" "yes|yes|yes|yes|yes" \
  "$(case "$raw" in *'"big":123456789012345678901234567890'*) echo yes;; *) echo no;; esac)|$(case "$raw" in *'"ver":1.10'*) echo yes;; *) echo no;; esac)|$(case "$raw" in *'"exp":1E+2'*) echo yes;; *) echo no;; esac)|$(case "$raw" in *'"neg":-0.0'*) echo yes;; *) echo no;; esac)|$(case "$raw" in *'[1.50,2]'*) echo yes;; *) echo no;; esac)"
check "  ...strings and the resolved value intact" "é ✓|$VALUE" "$(tf .uni)|$(tf .github_token)"

# ── The prepare_destroy.sh call path, exactly as written there ───────────────
PD_DIR="$TMP_DIR/pd"
mkdir -p "$PD_DIR"
sed -n '/^# >>> resolve_sensitive_refs$/,/^# <<< resolve_sensitive_refs$/p' "$SCRIPT_DIR/prepare_destroy.sh" > "$PD_DIR/call.sh"
cp "$RESOLVE" "$PD_DIR/resolve_sensitive_refs.sh"
check "prepare_destroy.sh runs the resolver with --best-effort and stops on failure" "yes|yes" \
  "$(grep -q 'resolve_sensitive_refs.sh" --best-effort' "$PD_DIR/call.sh" && echo yes || echo no)|$(grep -q '|| exit 1' "$PD_DIR/call.sh" && echo yes || echo no)"
pd_run() {
  OUT=$(cd "$TMP_DIR" && PATH="$TMP_DIR:$PATH" STUB_DIR="$TMP_DIR/stub" TARGET_DIR="$TMP_DIR/mod" \
    PROJECT_ID="tec-rad-ui-test" DEPLOYMENT_ID="$DEP" FILES_PATH="gs://b/deployments/M/$DEP/files" \
    bash -c 'source "$1"; echo AFTER' _ "$PD_DIR/call.sh" 2>&1)
  RC=$?
}
setup '{"github_token":""}' "$(ref "$OWN")"
pd_run
check "via prepare_destroy: resolved into TARGET_DIR's tfvars, and the script continues" "0|$VALUE|yes" \
  "$RC|$(tf .github_token)|$(printf '%s' "$OUT" | grep -q '^AFTER$' && echo yes || echo no)"
setup '{"github_token":""}' "$(ref "$OWN")"
rm -f "$TMP_DIR/stub/secrets/$OWN"
pd_run
check "via prepare_destroy: a missing secret warns and the destroy continues" "0|yes" "$RC|$(printf '%s' "$OUT" | grep -q '^AFTER$' && echo yes || echo no)"
setup '{"github_token":""}' '{"github_token":"projects/tec-rad-ui-test/secrets/stripe-secret-key/versions/latest"}'
pd_run
check "via prepare_destroy: an ownership refusal stops the destroy" "1|no" "$RC|$(printf '%s' "$OUT" | grep -q '^AFTER$' && echo yes || echo no)"

# ── Ownership (security review 2026-12-17) ─────────────────────────────────
# The secret NAME is an ambiguous encoding: "a-b"+"c" and "a"+"b-c" are both
# deployment-var-a-b-c. Inputs it could confuse are refused, never cleaned.
setup '{"c":""}' '{"c":"projects/tec-rad-ui-test/secrets/deployment-var-a-b-c/versions/latest"}'
printf 'v' > "$TMP_DIR/stub/secrets/deployment-var-a-b-c"
RUN_DEP="a-b" run
check "COLLISION: deployment \"a-b\" cannot claim deployment-var-a-b-c (it is \"a\"'s \"b-c\")" "1|0" "$RC|$(accesses)"
RUN_DEP="a-b" run --best-effort
check "  ...not even in a destroy" "1" "$RC"

setup '{"github_token":""}' "$(ref "$OWN")"
printf '{"annotations":{"rad-deployment-id":"f00dbeef","rad-variable-name":"github_token"}}' > "$TMP_DIR/stub/meta/$OWN"
run
check "ANNOTATION MISMATCH: refused before the value is read" "1|0|" "$RC|$(accesses)|$(tf .github_token)"
run --best-effort
check "  ...and refused in a destroy too" "1" "$RC"

setup '{"github_token":""}' "$(ref "$OWN")"
printf '{"annotations":{"rad-deployment-id":"%s","rad-variable-name":"db_password"}}' "$DEP" > "$TMP_DIR/stub/meta/$OWN"
run
check "annotation naming another variable is refused" "1" "$RC"

setup '{"github_token":""}' "$(ref "$OWN")"
printf '{"annotations":{"rad-deployment-id":"%s","rad-variable-name":"github_token"}}' "$DEP" > "$TMP_DIR/stub/meta/$OWN"
run
check "matching annotations: resolved" "0|$VALUE" "$RC|$(tf .github_token)"

LONG=$(printf 'x%.0s' $(seq 1 300))
setup "{\"$LONG\":\"\"}" "{\"$LONG\":\"projects/tec-rad-ui-test/secrets/deployment-var-$DEP-$LONG/versions/latest\"}"
run
check "an overlong variable name is refused, not truncated" "1|0" "$RC|$(accesses)"

setup '{"github_token":""}' "$(ref "$OWN")"
RUN_DEP="$(printf 'a%.0s' $(seq 1 65))" run
check "an overlong deployment id is refused, not truncated" "1" "$RC"

setup '{"x.y":""}' '{"x.y":"projects/tec-rad-ui-test/secrets/deployment-var-'"$DEP"'-x-y/versions/latest"}'
run
check "a variable name the cleaning would alter is refused" "1|0" "$RC|$(accesses)"

setup '{"github_token":""}' '{"github_token":"projects/tec-rad-ui-test/secrets/deployment-var-c41f-0a9e-github_token/versions/latest"}'
RUN_DEP="c41f/0a9e" run
check "a deployment id the cleaning would alter is refused" "1" "$RC"

setup '{"github_token":""}' '{"github_token":"projects/tec-rad-ui-test/secrets/'"$OWN"'/versions/3"}'
run
check "only the exact reference (versions/latest) is accepted" "1" "$RC"

setup '{"github_token":""}' '{"github_token":"projects/tec-rad-ui-test/secrets/'"$OWN"'-x/versions/latest"}'
run
check "a reference that merely STARTS with the own id is refused" "1" "$RC"

if [ "$failures" -gt 0 ]; then
  echo "❌ $failures check(s) failed"
  exit 1
fi
echo "✅ all checks passed"
