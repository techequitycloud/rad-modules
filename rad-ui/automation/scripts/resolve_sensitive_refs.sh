#!/usr/bin/env bash
# Fill the build's LOCAL terraform.tfvars.json with the sensitive module
# variables the platform keeps in Secret Manager, so their values never have to
# be stored in the deployments bucket.
#
# WHY. The webapp keeps each sensitive variable (a GitHub PAT, an API key) in a
# secret of the deployment's own, `deployment-var-<deploymentId>-<name>`, and
# publishes it BY REFERENCE: rad-automation's deployment_create writes the
# variable BLANK to files/terraform.tfvars.json and the reference to
# files/sensitive-refs.json beside it ({"<name>": "projects/<p>/secrets/<id>/
# versions/latest"}). Before this, the value itself sat in terraform.tfvars.json
# in the bucket. This script reads each referenced secret at apply time and
# writes it into ./terraform.tfvars.json in the module directory -- the copy
# the build already downloaded, which every archive excludes and no step
# uploads or prints (CLAUDE.md, "Deployment pipelines: rules").
#
# Run in the module directory, before `tofu plan`. Environment:
#   PROJECT_ID     the build's project (where the secrets live)
#   DEPLOYMENT_ID  the deployment being built
#   FILES_PATH     gs://<bucket>/deployments/<module>/<id>/files
# Argument: --best-effort for a destroy, which proceeds with a blank where a
# secret is gone (the webapp deletes them when a teardown is queued, audit
# Q-32). Create and update FAIL CLOSED: applying a blank in place of a
# credential the user configured strips it from the deployment.
#
# What it trusts. A reference must name the BUILDING deployment's own secret,
# spelled exactly as the webapp's sensitiveSecretName spells it, in this
# project; anything else (stripe-secret-key, another tenant's variable) is
# refused before any secret is read. Only a variable the file holds BLANK is
# filled: a value already there is an older file that carries it and wins.
#
# Never prints a value: names only. No `set -x`. Values pass through files in a
# private temp directory, never through a command line.
#
# Exit: 0 done (or nothing to do), 1 refused or unreadable (create/update).

set -uo pipefail
set +x

BEST_EFFORT=false
[ "${1:-}" = "--best-effort" ] && BEST_EFFORT=true

TFVARS="terraform.tfvars.json"

log() { echo "[$(date +'%H:%M:%S')] $1"; }

fail() {
    log "❌ RAD_SENSITIVE_REFS_FAILED: $1"
    if [ "$BEST_EFFORT" = true ]; then
        log "   continuing (destroy): the variable stays blank"
        return 0
    fi
    exit 1
}

for v in PROJECT_ID DEPLOYMENT_ID FILES_PATH; do
    if [ -z "${!v:-}" ]; then
        log "❌ RAD_SENSITIVE_REFS_FAILED: $v is not set"
        [ "$BEST_EFFORT" = true ] && exit 0
        exit 1
    fi
done

umask 077
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# No sidecar: a deployment built before references existed. Its tfvars carry
# whatever they carry; nothing to do.
if ! gsutil -q cp "$FILES_PATH/sensitive-refs.json" "$WORK/refs.json" 2>/dev/null; then
    log "ℹ️  No sensitive-refs.json - no sensitive variables to resolve"
    exit 0
fi

if ! jq -e 'type == "object"' "$WORK/refs.json" >/dev/null 2>&1; then
    log "❌ RAD_SENSITIVE_REFS_FAILED: sensitive-refs.json is not a JSON object"
    [ "$BEST_EFFORT" = true ] && exit 0
    exit 1
fi

COUNT=$(jq 'length' "$WORK/refs.json")
if [ "$COUNT" = "0" ]; then
    log "ℹ️  No sensitive variables referenced"
    exit 0
fi

if [ ! -f "$TFVARS" ] || ! jq -e 'type == "object"' "$TFVARS" >/dev/null 2>&1; then
    log "❌ RAD_SENSITIVE_REFS_FAILED: $TFVARS is missing or not a JSON object"
    [ "$BEST_EFFORT" = true ] && exit 0
    exit 1
fi

# The webapp's sensitiveSecretName: [^a-zA-Z0-9_-] -> "-", capped at 255.
clean() { printf '%s' "$1" | sed 's/[^a-zA-Z0-9_-]/-/g'; }
OWN_PREFIX="deployment-var-$(clean "$DEPLOYMENT_ID")-"

log "🔐 Resolving $COUNT sensitive variable(s) from Secret Manager..."

while IFS= read -r name; do
    if ! printf '%s' "$name" | grep -Eq '^[A-Za-z_][A-Za-z0-9_-]*$'; then
        fail "a reference names an invalid variable"
        continue
    fi
    ref=$(jq -r --arg n "$name" '.[$n] | if type == "string" then . else "" end' "$WORK/refs.json")
    expected_id="${OWN_PREFIX}$(clean "$name")"
    expected_id="${expected_id:0:255}"
    if ! printf '%s' "$ref" | grep -Eq "^projects/${PROJECT_ID}/secrets/${expected_id}/versions/(latest|[0-9]+)$"; then
        fail "the reference for \"$name\" is not this deployment's own secret"
        continue
    fi
    version="${ref##*/}"

    # Fill only a blank. A non-blank value is a file that still carries it.
    if ! jq -e --arg n "$name" '(.[$n] // "") as $v | ($v == "" or $v == {} or $v == [])' "$TFVARS" >/dev/null; then
        log "ℹ️  $name already has a value in $TFVARS - left as it is"
        continue
    fi

    if ! gcloud secrets versions access "$version" --secret="$expected_id" --project="$PROJECT_ID" \
            --quiet > "$WORK/value" 2>"$WORK/err"; then
        fail "could not read the secret for \"$name\" ($(head -c 200 "$WORK/err" | tr '\n' ' '))"
        continue
    fi
    if [ ! -s "$WORK/value" ]; then
        fail "the secret for \"$name\" is empty"
        continue
    fi

    # Raw file -> JSON string -> into the tfvars, so the value never appears
    # on a command line (jq -R -s reads stdin raw; --slurpfile reads JSON).
    jq -R -s '.' < "$WORK/value" > "$WORK/value.json"
    if jq --arg n "$name" --slurpfile v "$WORK/value.json" '.[$n] = $v[0]' "$TFVARS" > "$WORK/tfvars.json"; then
        cat "$WORK/tfvars.json" > "$TFVARS"
        log "✅ $name resolved"
    else
        fail "could not write \"$name\" into $TFVARS"
    fi
    rm -f "$WORK/value" "$WORK/value.json" "$WORK/tfvars.json"
done < <(jq -r 'keys[]' "$WORK/refs.json")

log "✅ Sensitive variables resolved into the local $TFVARS (not uploaded)"
exit 0
