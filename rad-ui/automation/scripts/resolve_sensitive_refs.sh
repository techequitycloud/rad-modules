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
# Argument: --best-effort, for a destroy. It tolerates ONLY a secret that is
# missing, unreadable or empty -- warned loudly (RAD_SENSITIVE_REFS_MISSING)
# and applied blank -- because a destroy that fails closed on missing data
# could leave a deployment impossible to tear down, and the user has no way to
# re-enter a value on a destroy. The webapp keeps the secrets until a destroy
# SUCCEEDS, so a destroy or its retry normally finds them. A reference that
# fails the ownership checks is refused even in a destroy: that is not missing
# data, it is a reference that must not be followed.
# Create and update FAIL CLOSED on everything: applying a blank in place of a
# credential the user configured strips it from the deployment.
#
# Ownership (security review 2026-12-17). The webapp's secret name cleans
# [^a-zA-Z0-9_-] to "-", truncates, and uses "-" as its separator, so the NAME
# is ambiguous: deployment "a-b" + variable "c" and deployment "a" + variable
# "b-c" are both deployment-var-a-b-c. So this script
#   1. refuses (never cleans) a DEPLOYMENT_ID outside [A-Za-z0-9_]{1,64} and a
#      variable name that is not a Terraform identifier, and any id over 255;
#   2. compares the WHOLE reference to the one string computed for (this
#      deployment, this name) -- no prefix or pattern match;
#   3. reads the secret's `rad-deployment-id` / `rad-variable-name`
#      annotations (set by the webapp at creation) and refuses a mismatch
#      BEFORE reading the value. A secret created before the annotations has
#      none; for it, the exact name check in 1-2 is the check.
# Only names deployment_create accepted are in the refs file: it refuses any
# name the deployment's module does not declare sensitive.
#
# Never prints a value: names only. No `set -x`. Values pass through files in a
# private temp directory, never through a command line.
#
# Value fidelity. Each value is trimmed exactly as the webapp's getSecretValue
# (utils/api.ts) trimmed it when it applied a kept secret itself (JS
# String.prototype.trim). The resolved values are SPLICED into the tfvars by
# python3 with every other number kept as its original literal: the builder
# image's jq is Debian's 1.6, which round-trips numbers through doubles
# (1.10 -> 1.1, 2^63 -> 9223372036854775807 -> 9223372036854776000).
#
# Failures print one line, `RAD_SENSITIVE_REFS_FAILED: <CODE>: <message> --
# <fix>` (or RAD_SENSITIVE_REFS_MISSING in a destroy), with CODE one of:
#   CONFIG             a required environment variable is unset
#   REFS_UNREADABLE    sensitive-refs.json exists but could not be read
#   REFS_MALFORMED     sensitive-refs.json or the tfvars is not a JSON object
#   OWNERSHIP          a reference is not this deployment's own secret
#   PERMISSION_DENIED  Secret Manager refused the build SA
#   SECRET_NOT_FOUND   the referenced secret does not exist
#   SECRET_EMPTY       the secret's value is empty (after trimming)
#   SECRET_UNREADABLE  any other Secret Manager error
#   WRITE_FAILED       the local tfvars could not be updated
# rad-automation's failure-diagnosis.js and deployment-error-help.ts match
# these; OWNERSHIP, CONFIG and REFS_MALFORMED are never worth a retry.
#
# Exit: 0 done (or nothing to do), 1 refused or unreadable.

set -uo pipefail
set +x

BEST_EFFORT=false
[ "${1:-}" = "--best-effort" ] && BEST_EFFORT=true

TFVARS="terraform.tfvars.json"

log() { echo "[$(date +'%H:%M:%S')] $1"; }

hint() {
    case "$1" in
        CONFIG)            echo "the pipeline step must set PROJECT_ID, DEPLOYMENT_ID and FILES_PATH" ;;
        REFS_UNREADABLE)   echo "the build SA could not read the deployment's files in the bucket; retry, then check its bucket access" ;;
        REFS_MALFORMED)    echo "files/ in the bucket is corrupt; re-run the deployment from the webapp so deployment_create rewrites it" ;;
        OWNERSHIP)         echo "the reference is not this deployment's own secret; do not retry -- investigate files/sensitive-refs.json" ;;
        PERMISSION_DENIED) echo "the build SA lacks the deploy-order step 2 grants (deployment-var accessor + metadata reader, rad-automation iam_permissions.tf)" ;;
        SECRET_NOT_FOUND)  echo "the secret was deleted; re-enter the value with an update from the webapp" ;;
        SECRET_EMPTY)      echo "the stored value is empty; re-enter it with an update from the webapp" ;;
        SECRET_UNREADABLE) echo "Secret Manager errored; retry the build" ;;
        WRITE_FAILED)      echo "the build workspace could not be written; retry the build" ;;
        *)                 echo "see rad-modules docs/dev/pipelines.md" ;;
    esac
}

# Trust failures: always fatal, destroy included.
refuse() {
    log "❌ RAD_SENSITIVE_REFS_FAILED: $1: $2 -- $(hint "$1")"
    exit 1
}

# Missing data: fatal for create/update, a loud warning for a destroy.
missing() {
    if [ "$BEST_EFFORT" = true ]; then
        log "⚠️  RAD_SENSITIVE_REFS_MISSING: $1: $2 -- destroying with this variable BLANK ($(hint "$1"))"
        return 0
    fi
    log "❌ RAD_SENSITIVE_REFS_FAILED: $1: $2 -- $(hint "$1")"
    exit 1
}

# Secret Manager stderr -> CODE. Only the code is logged, never the stderr
# (it can quote a resource name, never a value, but keep the line short).
gcloud_code() {
    if grep -q 'PERMISSION_DENIED\|403' "$1"; then echo PERMISSION_DENIED
    elif grep -q 'NOT_FOUND\|404' "$1"; then echo SECRET_NOT_FOUND
    else echo SECRET_UNREADABLE
    fi
}

ID_RE='^[A-Za-z0-9_]{1,64}$'
NAME_RE='^[A-Za-z_][A-Za-z0-9_-]{0,127}$'

for v in PROJECT_ID DEPLOYMENT_ID FILES_PATH; do
    [ -n "${!v:-}" ] || refuse CONFIG "$v is not set"
done

umask 077
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# A sidecar that does not EXIST is an older deployment: nothing to do. Any
# other failure to read it (403, 503, a timeout) is NOT "no sidecar": treating
# it so would apply blanks in place of the user's credentials.
if ! gsutil -q cp "$FILES_PATH/sensitive-refs.json" "$WORK/refs.json" 2>"$WORK/gsutil_err"; then
    if grep -q 'No URLs matched' "$WORK/gsutil_err" \
        || grep -Eq '(^|[^A-Za-z])NotFoundException: 404' "$WORK/gsutil_err"; then
        log "ℹ️  No sensitive-refs.json - no sensitive variables to resolve"
        exit 0
    fi
    missing REFS_UNREADABLE "could not read sensitive-refs.json ($(head -c 200 "$WORK/gsutil_err" | tr '\n' ' '))"
    exit 0
fi

jq -e 'type == "object"' "$WORK/refs.json" >/dev/null 2>&1 \
    || refuse REFS_MALFORMED "sensitive-refs.json is not a JSON object"

COUNT=$(jq 'length' "$WORK/refs.json")
if [ "$COUNT" = "0" ]; then
    log "ℹ️  No sensitive variables referenced"
    exit 0
fi

if [ ! -f "$TFVARS" ] || ! jq -e 'type == "object"' "$TFVARS" >/dev/null 2>&1; then
    missing REFS_MALFORMED "$TFVARS is missing or not a JSON object"
    exit 0
fi

# 1. Refused, never cleaned: an id with "-" (the separator) or anything the
#    webapp's cleaning would change could alias another deployment's names.
#    [[ =~ ]] matches the WHOLE string; grep would match any one line of it.
[[ "$DEPLOYMENT_ID" =~ $ID_RE ]] || refuse OWNERSHIP "DEPLOYMENT_ID is not an unambiguous id"

# Every key must be a single-line identifier BEFORE keys are read line by line.
jq -e 'keys | all(test("\\A[A-Za-z_][A-Za-z0-9_-]{0,127}\\z"))' "$WORK/refs.json" >/dev/null 2>&1 \
    || refuse OWNERSHIP "a reference names an invalid variable"

log "🔐 Resolving $COUNT sensitive variable(s) from Secret Manager..."

mkdir "$WORK/values"
while IFS= read -r name; do
    [[ "$name" =~ $NAME_RE ]] || refuse OWNERSHIP "a reference names an invalid variable"
    secret_id="deployment-var-${DEPLOYMENT_ID}-${name}"
    [ "${#secret_id}" -le 255 ] || refuse OWNERSHIP "the secret id for \"$name\" is over 255 characters"
    # 2. The WHOLE reference, against the one string it may be.
    ref=$(jq -r --arg n "$name" '.[$n] | if type == "string" then . else "" end' "$WORK/refs.json")
    if [ "$ref" != "projects/${PROJECT_ID}/secrets/${secret_id}/versions/latest" ]; then
        refuse OWNERSHIP "the reference for \"$name\" is not this deployment's own secret"
    fi

    # Fill only a blank. A non-blank value is a file that still carries it.
    if ! jq -e --arg n "$name" '(.[$n] // "") as $v | ($v == "" or $v == {} or $v == [])' "$TFVARS" >/dev/null; then
        log "ℹ️  $name already has a value in $TFVARS - left as it is"
        continue
    fi

    # 3. Whose secret is it, by its own annotations, before reading a value.
    if ! gcloud secrets describe "$secret_id" --project="$PROJECT_ID" --format=json \
            --quiet > "$WORK/meta.json" 2>"$WORK/err"; then
        missing "$(gcloud_code "$WORK/err")" "could not describe the secret for \"$name\""
        continue
    fi
    owner=$(jq -r '(.annotations // {})["rad-deployment-id"] // ""' "$WORK/meta.json")
    owned_name=$(jq -r '(.annotations // {})["rad-variable-name"] // ""' "$WORK/meta.json")
    if [ -n "$owner" ] || [ -n "$owned_name" ]; then
        if [ "$owner" != "$DEPLOYMENT_ID" ] || [ "$owned_name" != "$name" ]; then
            refuse OWNERSHIP "the secret for \"$name\" is annotated with a different owner"
        fi
    else
        log "ℹ️  $name: secret predates owner annotations; exact name match only"
    fi

    if ! gcloud secrets versions access latest --secret="$secret_id" --project="$PROJECT_ID" \
            --quiet > "$WORK/values/$name" 2>"$WORK/err"; then
        rm -f "$WORK/values/$name"
        missing "$(gcloud_code "$WORK/err")" "could not read the secret for \"$name\""
        continue
    fi
    # Empty after the webapp's trim is empty.
    if ! python3 - "$WORK/values/$name" <<'PY'
import sys
WS = " \t\n\v\f\r                 　﻿"
with open(sys.argv[1], encoding="utf-8", errors="surrogateescape") as f:
    sys.exit(0 if f.read().strip(WS) else 1)
PY
    then
        rm -f "$WORK/values/$name"
        missing SECRET_EMPTY "the secret for \"$name\" is empty"
        continue
    fi
    log "✅ $name resolved"
done < <(jq -r 'keys[]' "$WORK/refs.json")

# Splice every resolved value into the tfvars in one pass. python3, not jq:
# only the resolved keys change, every other value keeps its exact literal.
if [ -n "$(ls -A "$WORK/values")" ]; then
    if ! python3 - "$TFVARS" "$WORK/values" "$WORK/tfvars.json" <<'PY'
import json, os, sys

tfvars, values_dir, out_path = sys.argv[1:4]
WS = " \t\n\v\f\r                 　﻿"

class Raw(str):
    """A number exactly as it was written."""

def dump(v):
    if isinstance(v, Raw):
        return str(v)
    if isinstance(v, dict):
        return "{" + ",".join(json.dumps(k, ensure_ascii=False) + ":" + dump(x) for k, x in v.items()) + "}"
    if isinstance(v, list):
        return "[" + ",".join(dump(x) for x in v) + "]"
    return json.dumps(v, ensure_ascii=False)

with open(tfvars, encoding="utf-8") as f:
    data = json.load(f, parse_int=Raw, parse_float=Raw, parse_constant=Raw)
for name in sorted(os.listdir(values_dir)):
    with open(os.path.join(values_dir, name), encoding="utf-8", errors="surrogateescape") as f:
        data[name] = f.read().strip(WS)
with open(out_path, "w", encoding="utf-8", errors="surrogateescape") as f:
    f.write(dump(data))
PY
    then
        refuse WRITE_FAILED "could not write the resolved values into $TFVARS"
    fi
    cat "$WORK/tfvars.json" > "$TFVARS" || refuse WRITE_FAILED "could not write $TFVARS"
fi

log "✅ Sensitive variables resolved into the local $TFVARS (not uploaded)"
exit 0
