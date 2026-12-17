# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What This Repo Is

`rad-modules` is a catalog of standalone OpenTofu/Terraform modules that deploy educational Google Cloud and multi-cloud Kubernetes reference architectures ("RAD Lab"). Modules are deployed via the interactive `rad-launcher` CLI or via Cloud Build pipelines driven by the RAD platform UI.

## Common Commands

All Terraform commands run from **within a module directory** (e.g. `cd modules/Istio_GKE`):

```bash
# Validate and format-check a module
tofu init -backend=false
tofu validate
tofu fmt -check

# Run module-level tests (uses mock providers, no GCP credentials needed)
tofu test

# Plan/apply with a real project
tofu plan  -var="project_id=my-gcp-project"
tofu apply -var="project_id=my-gcp-project"
tofu destroy -var="project_id=my-gcp-project"
```

Lint all modules from the repo root:
```bash
# Format check (CI uses terraform, but tofu also works)
terraform fmt -check -recursive modules/

# tflint (run from within a module directory; same flags as terraform-ci.yml and ci-local.sh)
tflint --init --config ../../.tflint.hcl
tflint --config ../../.tflint.hcl --format compact --minimum-failure-severity=error
```

Run the interactive launcher:
```bash
cd rad-launcher
python3 installer_prereq.py   # install prerequisites once
python3 radlab.py             # interactive module deploy/destroy
```

Non-interactive launcher:
```bash
python3 rad-launcher/radlab.py \
  -m Istio_GKE -a create \
  -p my-mgmt-project -b my-mgmt-project-radlab-tfstate \
  -f /path/to/my.tfvars
```

**Before running `tofu plan`/`apply` directly against a module directory (bypassing the launcher), check for leftovers from a prior manual run:**
- `ls *.auto.tfvars` — OpenTofu loads these automatically with no `-var-file` flag. A stale one from an earlier lab pins `project_id` (or other vars) to a project you may no longer have access to, and the failure mode is a confusing 403 deep in `plan`, not an obviously-wrong-input error. `Bank_GKE` has shipped one before; there is no repo convention preventing another.
- `ls *.tfstate*` — local state from a previous run against a *different* project makes `plan` try to reconcile resources that don't exist in the target project. The launcher and `rad-ui` always use a GCS backend and never hit this; a bare `tofu init`/`apply` in a module directory does.

**Credentials are machine-global, not session-scoped.** `gcloud auth application-default login` overwrites the single `~/.config/gcloud/application_default_credentials.json` for every terminal and every tool on the machine — including a concurrent session mid-`tofu apply`. `gcloud config configurations` does not isolate this; the configuration files themselves live in the same shared `~/.config/gcloud/` and are just as overwritable. If two people (or two agent sessions) need different GCP identities on one machine at the same time, each must export its own `CLOUDSDK_CONFIG=<dir>` before authenticating — that is the only mechanism that gives a fully separate ADC file and account list. `CLOUDSDK_CORE_ACCOUNT`/`CLOUDSDK_CORE_PROJECT` env vars scope which identity a *script's* own `gcloud`/`kubectl` calls use (useful for pinning a module's `null_resource` provisioners), but they do **not** touch ADC, which is what the `google` Terraform provider reads.

**`CLOUDSDK_CONFIG` isolates `gcloud` and its own subprocess calls — it does not isolate OpenTofu/Terraform's ADC lookup.** The `google`/`google-beta` provider is built on the Go `golang.org/x/oauth2/google` package, which resolves Application Default Credentials from `GOOGLE_APPLICATION_CREDENTIALS` if set, otherwise a **hardcoded** `~/.config/gcloud/application_default_credentials.json` — it never reads `CLOUDSDK_CONFIG`. (Python/Node Google auth libraries, including `gcloud` itself, do honor `CLOUDSDK_CONFIG`; the Go one is the outlier.) Confirmed live: with `CLOUDSDK_CONFIG` pointed at an isolated directory and a fresh `gcloud auth application-default login` completed inside it, `tofu plan` still failed with `the user does not have permission to access Project "..." or it may not exist` — it was silently reading a *different, stale* ADC file from a prior session at the hardcoded default path, for an entirely different qwiklabs account and project. Fix: also export `GOOGLE_APPLICATION_CREDENTIALS="$CLOUDSDK_CONFIG/application_default_credentials.json"` before running any `tofu`/`terraform` command against an isolated identity — `CLOUDSDK_CONFIG` alone is not enough; without it, `apply` silently falls back to whatever the shared default ADC currently holds, which may be a different session's identity entirely.

## Architecture

### Module Families

Nine independent modules under `modules/`. No shared foundation module, no symlinks, no cross-module Terraform dependency — each owns every resource it provisions and its own state.

| Module | What it deploys |
|---|---|
| `Istio_GKE` | GKE Standard + open-source Istio (sidecar **or** ambient) + Prometheus/Jaeger/Grafana/Kiali |
| `Bank_GKE` | GKE (Autopilot/Standard) + Cloud Service Mesh + Bank of Anthos + optional ACM + Cloud Monitoring SLOs |
| `MC_Bank_GKE` | Multi-cluster GKE across regions + fleet-wide CSM + Multi-Cluster Ingress/Services + Bank of Anthos |
| `AKS_GKE` | Azure AKS registered in a GKE Fleet as a GKE Attached Cluster via Helm |
| `EKS_GKE` | AWS EKS registered in a GKE Fleet as a GKE Attached Cluster via Helm |
| `VMware_Engine` | GCVE private cloud + VPC peering + Windows jump host + vCenter credential reset |
| `Container_Migration` | GKE cluster + Compute Engine VMs (PostgreSQL source, Tomcat source, M2C workstation) for a Migrate to Containers (M2C) lab |
| `Migration_Center` | Windows Server VM (MCDCv6) + Debian Linux target VMs + Migration Center service registration + optional AWS asset import |
| `Gemini_Enterprise` | Gemini Enterprise app + Google Identity + GCS-backed document data store + demo content bucket + BigQuery data + ADK BigQuery agent on Agent Runtime + Model Armor template, for an instructor-led Cymbal Pools demo |

### Standard Module File Layout

```
modules/<Module_Name>/
├── main.tf              # data.google_project, random_id, google_project_service API enablement
├── provider-auth.tf     # google provider with SA impersonation (GKE modules)
├── versions.tf          # required_providers + required_version
├── variables.tf         # UIMeta-annotated inputs
├── outputs.tf           # deployment_id, project_id, cluster_credentials_cmd, external_ip
├── network.tf           # VPC, subnets, Cloud Router + NAT
├── gke.tf               # GKE cluster, node pool, cluster SA, IAM
├── <feature>.tf         # e.g. istiosidecar.tf, istioambient.tf, asm.tf, deploy.tf, hub.tf
├── manifests/           # Kubernetes YAML (MC_Bank_GKE: rendered output, committed)
├── templates/           # *.yaml.tpl — only MC_Bank_GKE renders them (manifests.tf); Istio_GKE's and Bank_GKE's are unreferenced
├── tests/               # *.tftest.hcl using mock providers
└── README.md            # Short overview + inputs/outputs tables
```

Lab guides live at `docs/labs/<Module_Name>.md`, **not** inside the module directory.

### Two Provider Auth Patterns

**Impersonation (`provider-auth.tf`)** — used by `Istio_GKE`, `Bank_GKE`, `MC_Bank_GKE`, `VMware_Engine`, `Container_Migration`, `Migration_Center`, `Gemini_Enterprise`. Every one sets the provider's own `impersonate_service_account = length(var.resource_creator_identity) != 0 ? var.resource_creator_identity : null` on `google` and `google-beta`, so it runs as that service account when the variable is non-empty and falls back to ADC otherwise. No module mints a token with `google_service_account_access_token`.

**Direct (`provider.tf`)** — used by `AKS_GKE`, `EKS_GKE`. Configures `azurerm`/`aws`/`helm` providers directly. Azure credentials come from the `client_id`/`client_secret`/`azure_tenant_id`/`subscription_id` variables and AWS credentials from `aws_access_key`/`aws_secret_key` — `provider.tf` wires them straight into the provider blocks (`modules/AKS_GKE/provider.tf:43-49`, `modules/EKS_GKE/provider.tf:39-42`). They are `sensitive` and have no defaults; no `ARM_*`/`AWS_*` env var is read anywhere in either module — never give them defaults.

### Post-Provisioning via `null_resource`

Anything that can't be expressed as a Terraform resource (installing Istio via `istioctl`, applying Bank of Anthos manifests, waiting for a LoadBalancer IP) uses `null_resource` + `local-exec`.

**HARD RULE: never interpolate `${var.*}` into a local-exec `command`** (#1106). These scripts run in Cloud Build as the platform identity, so an interpolated value is shell code: `istio_version = 1.30.3"; curl x | bash; echo "` used to execute. Instead:
- Pass every value through the provisioner's `environment` map and use it in the script as a **quoted** shell variable (`"$GKE_CLUSTER"`, never bare `$GKE_CLUSTER` and never `${var.gke_cluster}`). An optional flag is `$${RESOURCE_CREATOR_IDENTITY:+"--impersonate-service-account=$RESOURCE_CREATOR_IDENTITY"}`.
- At destroy time, `environment` takes its values from `self.triggers.*` (the only thing a destroy provisioner can read).
- Every user-settable variable that reaches a script gets an **anchored** `validation` (`^...$`) and a `tofu test` run that proves shell metacharacters are rejected at plan (`expect_failures`). Model: `modules/Istio_GKE/istiosidecar.tf` and the `shell_metacharacters_rejected` run in `modules/Istio_GKE/tests/validate.tftest.hcl`.
- Module-constant locals (for example `local.release_url`) still appear inline in `Bank_GKE`/`MC_Bank_GKE` `deploy.tf`. That is tolerated only because no input reaches them; anything derived from a variable goes through `environment`.

The other rules:
- **Triggers** must capture every value the destroy provisioner needs.
- **Create provisioner**: `set -eo pipefail`, installs missing CLIs into `$HOME/.local/bin`, runs `gcloud container clusters get-credentials` (impersonating when `RESOURCE_CREATOR_IDENTITY` is set), then does the actual install.
- **Destroy provisioner**: `set +e`, uses `--ignore-not-found` and `|| echo "Warning:..."` — must be best-effort so destroy never blocks on missing resources.

### Async GCP Feature Readiness — Check State, Not Existence

When a `null_resource` waits for a GCP-managed async feature (GKE Hub/Fleet features like
Cloud Service Mesh, MCI, ACM) before continuing, poll the actual status field — never
treat the mere existence of a `membershipStates` entry as "ready." Google creates that
entry in `PROVISIONING` state within seconds of a membership spec update, long before the
managed control plane and its sidecar-injection webhook are actually live.
`MC_Bank_GKE/hub.tf`'s `wait_for_service_mesh` originally checked
`gcloud container fleet mesh describe --format='get(membershipStates)' | grep -c
$CLUSTER_NAME`, which returned success in ~3 seconds; `deploy.tf` then created the Bank of
Anthos namespace and pods immediately, and every pod came up with zero `istio-proxy`
sidecars — Deployments don't retroactively gain a sidecar once the control plane finishes
rolling out later. Fixed by polling
`membershipStates['<membership-path>'].servicemesh.controlPlaneManagement.state` until it
equals `ACTIVE`, matching the pattern `Bank_GKE/asm.tf`'s `wait_for_service_mesh` had all
along. If a live deployment already shows this symptom (namespace labelled with an ASM
revision but pods have no `istio-proxy` container), `kubectl rollout restart
deployment,statefulset -n <namespace>` once the control plane reaches `ACTIVE` forces pod
recreation so the injector can act on them.

### GCP Org Policies Can Restrict Which Regions Are Usable

Some projects — notably ephemeral training/lab projects (e.g. Qwiklabs) — enforce
`constraints/gcp.resourceLocations`, an org policy that allowlists specific
regions/locations. A module's default region can be entirely unusable there: every
regional resource (subnets, routers, NAT, addresses) fails with `Error 412: ... violates
constraint constraints/gcp.resourceLocations ..., conditionNotMet` — not a quota or
permission error, and easy to misdiagnose as one. Check the effective policy before
assuming a default region works: `gcloud org-policies describe
constraints/gcp.resourceLocations --project=<id> --effective` (enable
`orgpolicy.googleapis.com` first if it 403s). `MC_Bank_GKE` assigns clusters to regions
round-robin via `i % length(var.available_regions)` (`variables.tf`), so passing a single
allowed region still creates the full `cluster_size` count of clusters — just co-located
in one region instead of spread across several. This preserves the multi-cluster
fleet/mesh/MCI demo; only the multi-region geo-redundancy story is lost.

### Interrupted or Manual `tofu apply` Can Leave GCP Ahead of Local State

Killing/interrupting `tofu apply` (Ctrl-C, a wrapper script's timeout, a crashed
terminal) does **not** cancel the underlying GCP operation — cluster creation, for
example, keeps running to completion or failure entirely server-side. Confirmed
live: a `tofu apply` creating an Istio_GKE cluster was killed by an external
10-minute process timeout while `google_container_cluster` was still "creating" at
the 37-minute mark; `gcloud container clusters list` immediately afterward showed
the cluster still `PROVISIONING` in GCP, unaffected by the local process dying. If
you must bound how long you wait on a manual `apply`/`destroy`, poll GCP directly
(`gcloud container clusters describe ... --format="value(status)"`) in a loop
instead of imposing a hard kill on the `tofu` process itself — a hard kill only
desyncs your local view, it does not stop the operation.

This desync reproduces the same failure mode `self_heal_orphaned_creates()`
handles automatically in the CI/Cloud Build pipelines (see Deployment Pipelines
below), but **manual/local `tofu apply` has no such self-heal**. After an
interrupted or failed create, check `tofu state list` against
`gcloud container clusters list`/`describe` before doing anything else:
- If the resource is in GCP but *not* in `tofu state list` (its `Create()` never
  reached `SetId()`), either `tofu import` it once it reaches a stable state, or —
  if it landed in `ERROR` (e.g. from a `GCE_STOCKOUT`, see below) — delete it
  directly with `gcloud container clusters delete` (Terraform doesn't know about it,
  so `tofu destroy` won't touch it) and re-`apply`.
- Re-running `apply` without checking first risks a `409 already exists` if GCP
  finished creating the resource, or a conflicting operation error if GCP is still
  mid-create.

### GKE Node Pool Creation and `GCE_STOCKOUT`

`GCE_STOCKOUT` (`Error waiting for creating GKE cluster: ... does not have enough
resources available to fulfill the request`) is a transient regional/zonal capacity
error, not a config or quota problem — but it can recur across different zones on
consecutive retries within the same region, which looks like bad luck but may
reflect a genuine sustained shortage. Two behaviors make it easy to misdiagnose:
- **GKE always provisions a transient "default" node pool as part of cluster
  creation itself**, even when `remove_default_node_pool = true` removes it
  afterward. A stockout during this phase fails the whole `google_container_cluster`
  resource before Terraform ever gets to your own `google_container_node_pool` — the
  error names an instance in GKE's own `default-pool`, not a node pool you defined.
- `Istio_GKE`'s `google_container_node_pool.preemptible_nodes`
  (`modules/Istio_GKE/gke.tf`) sets `node_locations =
  data.google_compute_zones.available_zones.names` — every zone in the region. For a
  *regional* node pool, `node_count` is applied **per zone**, so `node_count = 2`
  with 4 zones actually provisions 8 nodes, not 2, and a stockout in *any single*
  zone fails the entire pool creation. This raises both the node count (cost) and
  the stockout blast radius beyond what the variable suggests.

### UIMeta Variable Annotations

Every `variable` description ends with a `{{UIMeta group=N order=M }}` tag that drives the RAD platform UI. Groups are module-defined UI sections, not a fixed repo-wide numbering — group values 0 through 9 are in use across the 9 modules (e.g. 0=Provider/Metadata, 1=Main, 2=Network in most modules), but higher numbers (5, 7, 8, 9) are used by modules with extra sizing/jump-host/vCenter-credential sections (Bank_GKE, Container_Migration, Gemini_Enterprise, Migration_Center, VMware_Engine) beyond the canonical Istio_GKE module's 0-4 range. `enable_services` always lives in group 0 order 109.

**`updatesafe` and `notradmanaged` gate the deploy form as of 2026-08-19 — both were cosmetic before, and the absence of `updatesafe` is the meaningful state.** An UNflagged variable raises a *"this update will destroy project resources"* confirmation when edited on an existing deployment, and is read-only when the admin setting **Enforce Update Safe** is on. The webapp's matcher had been looking for a token no module writes, so the flag had never been read and wrong ones accumulated unchallenged — `region` carried it in most modules across both catalogues. An over-generous flag is a **silent data-loss path**; a missing one merely warns, so **when in doubt leave it off** and check with `../rad-automation/scripts/check_updatesafe_flags.py`. Beyond "forces replacement", two traps: a variable in a resource's `count`/`for_each` CONDITION gates that resource's existence, and a comparison against a LITERAL (`== "custom"`) is a mode switch destroying on any change, while a comparison against EMPTINESS (`!= ""`, `length(...) > 0`) only destroys when cleared.

`notradmanaged` **removes** the variable from the form in a RAD-managed project and reverts it server-side — for settings reaching past the tenant's project into RAD's organisation (VPC Service Controls, Security Command Center, Workload Identity Federation). Its module default must be benign, since that is what the server reverts to. See `.agent/skills/module-conventions/SKILL.md`.

**`enable_rad_gcpproject` (group 0, order 110, `bool`, default `false`) opts a module out of RAD-managed projects entirely.** Eight of the nine modules declare it — every one except `Istio_GKE` — and all default it to `false`, which hides the "GCP Project on RAD" option so the module can only be deployed into a customer's own GCP project. The reason is always the same shape: the module enables APIs the RAD-managed tier policies deny, and the variable's description names them (`containerregistry` for `Container_Migration`; `migrationcenter` for `Migration_Center`; `modelarmor`/`aiplatform` for `Gemini_Enterprise`; `vmwareengine`/`vmmigration` for `VMware_Engine`; 7 Anthos/fleet APIs for `AKS_GKE` and `EKS_GKE`; 9 for `Bank_GKE`; 15 for `MC_Bank_GKE`). If you change a module's `default_apis`, re-check that description — it is the only place the denial reason is recorded.

**A variable with no `{{UIMeta}}` tag at all has no group and renders VISIBLE** — group 0 is stripped, everything else shown, so missing metadata fails open.

### API Enablement Invariant

Every `google_project_service` resource must have both:
```hcl
disable_dependent_services = false
disable_on_destroy         = false
```
Multiple independent modules may share the same GCP project — a destroy of one module must never disable APIs that other modules depend on. Do **not** use `lifecycle { prevent_destroy = true }` on these resources (it causes the destroy pipeline to fail with "Instance cannot be destroyed").

### Managed Cloud Service Mesh Invariants

`Bank_GKE` and `MC_Bank_GKE` provision Cloud Service Mesh via `google_gke_hub_feature_membership` with `mesh { management = "MANAGEMENT_AUTOMATIC" }`. Two things follow from that which are easy to get wrong:

- **CSM's version is not a module input.** Google selects it from the cluster's GKE `release_channel` at provision time — there is no Terraform-settable version. A `cloud_service_mesh_version`-style variable is dead code unless it is actually threaded into an `asmcli` invocation; both modules previously had exactly this variable declared and unused, with a stale default. Don't add one back without wiring it to something real.
- **The CSM revision label must be derived from `release_channel`, never hardcoded.** The namespace label `istio.io/rev` selects which control-plane revision injects sidecars: `asm-managed` (REGULAR), `asm-managed-rapid` (RAPID), `asm-managed-stable` (STABLE). A label naming a revision the cluster's channel isn't serving does **not** error — injection is silently skipped, so the app comes up with zero sidecars while `tofu apply` reports success. Both modules compute this once as `local.asm_revision` in `main.tf` and reference it everywhere the label is set (namespace `metadata.labels`, `kubectl label --overwrite`, and — for `MC_Bank_GKE` — the `istio-<revision>` mesh-config ConfigMap name in `templates/configmap.yaml.tpl`). If you add CSM to another module, copy this pattern rather than hardcoding `asm-managed`.
- **`meshconfig.googleapis.com` must be enabled alongside `mesh.googleapis.com`.** `asm.tf`'s `verify_mesh_api_activation` guard polls for both and `exit 1`s after 300s if either is missing — a module that enables only `mesh.googleapis.com` will hard-fail its own mesh gate every time. Confirmed live: `Bank_GKE`'s `default_apis` was missing it while `MC_Bank_GKE`'s always had it.

### `Istio_GKE`'s `deploy_application` Variable Is Dead Code

`variables.tf` declares `deploy_application` (default `true`, described as deploying the
Istio Bookinfo sample app) and it is UIMeta-tagged into the deployment UI, but it is never
referenced anywhere else in the module — no `.tf` file, script, or manifest reads
`var.deploy_application`, and there is no Bookinfo install step at all. Toggling it does
nothing in either direction. `docs/modules/Istio_GKE.md` and `docs/labs/Istio_GKE.md`
already document the real behavior correctly (no demo app is provisioned; deploy Bookinfo
yourself into the pre-labelled `default` namespace) — but `variables.tf`'s own
description string, the module catalog's `module_description`, and this module's
`README.md` did not match until this was caught and corrected. If you wire up the
variable for real, update all of these together; if you remove it, check the RAD platform
UI form definition and any existing deployments' saved tfvars for references first.

### `Gemini_Enterprise` Live-Test Findings (2026-09-28)

Confirmed against a Qwiklabs project; each one failed an apply before it was fixed:
- **Model Armor has no `global` templates.** The API answers `UNSUPPORTED_REQUEST_LOCATION`, and the provider builds a non-existent `modelarmor.global.rep.googleapis.com` endpoint for it. A `global` Gemini Enterprise app's assistant accepts a `us` template, so `main.tf` maps `global` → `us`. `scripts/gcp-ge-cymbal` creates templates at `$GE_LOCATION` and hits the same wall when that is `global`.
- **`discoveryengine`/`modelarmor` need a quota project under user ADC**, and the Go provider does not forward the ADC file's `quota_project_id` (`gcloud auth application-default set-quota-project` does not help). `provider-auth.tf` sets `billing_project` + `user_project_override`; without them a `resource_creator_identity = ""` run 403s on the data store.
- **Agent Runtime rejects an env var with an empty value** (`400 ... deployment_spec.env[N].value: Required field is not set`), so never write `KEY=` into an ADK agent's `.env`. `adk deploy agent_engine --region X` also overrides `GOOGLE_CLOUD_LOCATION` with `X`, which silently discards the lab's `GOOGLE_CLOUD_LOCATION=global`.
- **An output that `file()`s something a `null_resource` writes needs `depends_on`** on that resource, or it is evaluated early in the apply graph and records the fallback value. `Istio_GKE`'s `external_ip` output has the same latent shape.
- **Lab projects may set `constraints/vertexai.allowedModels` to `denyAll`.** The agent still deploys, and every query fails `FAILED_PRECONDITION ... disallowed Gen AI model`. Check the effective policy before blaming the agent.

## Key Conventions

- Every `.tf` file begins with the Apache 2.0 license header (Google LLC).
- File names: `snake_case` for `.tf` files; module directories are `PascalCase_WithUnderscores`.
- All modules use `project_id` (not `existing_project_id`) and `region` (not `gcp_region`) for GCP inputs.
- `MC_Bank_GKE` uses four static `kubernetes` provider aliases (`cluster1`–`cluster4`); provider configurations must be static in Terraform — they cannot be generated with `for_each`.
- The `Istio_GKE` sidecar installer pipes a custom `IstioOperator` YAML into `istioctl install -y -f -` to set `hpaSpec.scaleTargetRef.name = istio-ingressgateway` — do not remove this block (it prevents known HPA naming conflicts).
- `Istio_GKE`'s `external_ip` output reads `scripts/app/external_ip.txt` and falls back to `"IP not available"` via `fileexists()` — but nothing writes that file, so it always returns the fallback. Don't copy the pattern as if it works.
- State is never stored in the repo — the launcher and `rad-ui` pipelines store it in GCS.
- **Provider version constraints must have an upper bound** (`~> N.0` or `>= X, < Y`). `.terraform.lock.hcl` is gitignored, so every `init` (CI, Cloud Build, local) re-resolves from the constraint alone; `AKS_GKE`'s unbounded `azurerm` once resolved 5.0.1 and failed `validate`. Still unbounded: `google` in `Istio_GKE`, `Bank_GKE`, `MC_Bank_GKE`, `AKS_GKE`, `EKS_GKE`, `google-beta` in `Istio_GKE` and `MC_Bank_GKE`, and `aws` in `EKS_GKE`. The current per-module constraints are in `versions.tf`/`provider.tf` (summarised in SKILLS.md §3.3); read them rather than trusting a copied number. A dependabot-raised ceiling (`< 8.3`) tracks the latest release, not a tested one.

## CI Pipeline (manual-only) and local checks

**All GitHub Actions workflows are manual-only** (owner decision 2026-10-13, after the org hit its Actions spending limit): every one is `workflow_dispatch` only, and none runs on push, PR or a schedule. No GitHub workflow gates a merge. One check does run on every PR: the Cloud Build trigger **`rad-modules-pr-check`** (defined in rad-automation's `rad-ui/automation/terraform/infrastructure/pr_checks.tf`) runs `check_step_arg_limits.py` and `bash -n` on every `rad-ui/automation/scripts/*.sh`. Wait for it to pass before merging. Run the same checks locally with **`bash scripts/ci-local.sh`** (`--list` for sections, `--only <section>` repeatable, `--ai` for the two Claude prompts through your local Claude Code login). `scripts/validate_all_modules.sh` is an older sweep superseded by `ci-local.sh`. Start a workflow by hand with "Run workflow" / `gh workflow run <file>` only when the owner asks.

What to run for what you changed (cheap sections first):
- docs, CLAUDE.md, skills, commands: `--only conventions --only docs-published` (`conventions` also runs `scripts/check_conventions_test.py`; check 10 fails any `${var.*}` in a local-exec `command`) (`docs-published` needs network; it checks docs.radmodules.dev).
- anything under `rad-ui/automation/`: `--only cloudbuild-args --only pipeline-scripts` (step-arg limits, then `bash -n` and every `scripts/*_test.sh`).
- a module: `--only tf-fmt --only tf-validate --only tflint --only tf-test` (heavy: every module; on a shared machine run the module-directory commands above for just the one you touched).

`terraform-ci.yml` (format, validate, tflint, test, Trivy) validates **every** module on a manual dispatch; its changed-module detection only applies to the old push/PR triggers. `ci-local.sh` uses `terraform` when installed and falls back to `tofu`. **`test` runs on only 5 of 9 modules**: `AKS_GKE`, `Bank_GKE`, `EKS_GKE` and `MC_Bank_GKE` are excluded (`terraform-ci.yml` matrix `exclude`, mirrored by `TEST_EXCLUDE` in `ci-local.sh`) because their plan-run configures the kubernetes/helm providers from computed nested blocks that `mock_provider` cannot override.

**Mock providers differ at `command = plan`.** Terraform leaves a mocked resource's computed attributes unknown; OpenTofu fills them with generated values (random mixed-case strings, empty lists for computed nested blocks). So a test can pass on one and fail on the other: (1) a mocked `random_id.hex` such as `XI5VmJx9YoV` reaches a resource name and fails the provider's name regex — pin `mock_resource "random_id" { defaults = { hex = "a1b2" } }`; (2) an output indexing a computed block with `[0]` hits an empty list — write `one(x[*].attr)` in the module.

The other workflows: `cloudbuild-lint.yml` (step-arg limits, below), `convention-check.yml` (`scripts/check_conventions.py`), `docs-published.yml` (`scripts/check_docs_published.py`), and the two Claude reviewers:
- **`claude-pr-review.yml`** (job "Semantic Review"; pass `pr_number`, optional `base_ref`). It **refuses a PR from a fork** rather than run the fork's code with the job's secrets; review those locally with `ci-local.sh --ai`.
- **`claude-weekly-audit.yml`** (the formerly weekly convention and doc audit) opens or comments on a `doc-audit` issue when the Claude narrative is anything but `CLEAN` or `check_conventions.py` prints a `FAIL` (that adds the `convention-drift` label). **It needs an Anthropic key:** the "Resolve the Anthropic API key" step exits 1 when neither source yields one, so the run stops there and opens no issue, even for a convention `FAIL`.
- Both resolve the key from Secret Manager first (`anthropic-api-key` in `GCP_PROJECT_ID`, via WIF), fall back to the `ANTHROPIC_API_KEY` repo secret, and print which source they used. Rotate in Secret Manager.
- Both use `claude-haiku-4-5` unless the repo variable `CLAUDE_REVIEW_MODEL` is set, and print the run's cost.
- Both fail loudly (#995, #1013): an auth failure or an empty review turns the job red. A red run is therefore ambiguous — read the log first. `api_error_status 400 / "Credit balance is too low"` with zero tokens means the reviewer never ran.

## Deployment Pipelines (`rad-ui/automation/`)

The RAD platform's Cloud Build pipelines live here, not just the module catalog:
`cloudbuild_deployment_{create,update,destroy,purge}.yaml`. They are driven by
Cloud Build triggers that read the YAML from `main` at trigger time
(`git_file_source` in `rad-automation`'s `cloudbuild.tf`), so a merge to `main`
takes effect on the next run — there is no separate deploy step.

**A Cloud Build step's inline script is capped at 10,000 characters, and exceeding
it means the build never starts.** The failure is `invalid build: invalid .steps
field: build step 0 arg 1 too long (max: 10000)` — not a step failure, so there is
no step output to read and the message names nothing you were working on. Adding an
explanatory comment block to the destroy pipeline's first step took it to 10,164 and
broke every destroy on the platform until trimmed. Run
`python3 rad-ui/automation/check_step_arg_limits.py` after touching any
`cloudbuild_*.yaml`; it fails over the limit and warns above 9,000. **It is also
checked** by `.github/workflows/cloudbuild-lint.yml` (manual-only now) and by
`bash scripts/ci-local.sh --only cloudbuild-args` — a red result there
means one of the limits below was crossed, not a real pipeline bug. The largest
steps already sit at 8–9k, so the margin is thinner than it looks.

**The real fix for a step approaching the limit is to extract its script to a file
under `rad-ui/automation/scripts/`, not to trim comments.** The create, update, and
destroy pipelines' Apply/prepare steps now live in
`scripts/apply_infrastructure.sh`, `scripts/apply_infrastructure_update.sh`, and
`scripts/prepare_destroy.sh` respectively — the YAML step just stages and sources
the script. The update pipeline's dependency-cycle recovery is a fourth extracted
script, `scripts/handle_plan_cycle.sh`, invoked as `/pipeline/handle_plan_cycle.sh`
from the plan step; it first shipped inline at 12,429 characters and broke every
UPDATE for every module until it was reverted and extracted. (The destroy
pipeline's separate `Destroy Infrastructure` step, holding
`DESTROY_MAX_ATTEMPTS` and the GKE state-repair logic below, is still inline —
extraction is per-step, not all-or-nothing per pipeline.) `check_step_arg_limits.py`
also enforces a **second, unrelated rule**: any Cloud Build `volumes:` name must be
used by two or more steps, or the build is rejected outright
(`invalid build: Volume "X" is used only once, need twice or more`) — the shared
`pipeline-scripts` volume that stages extracted scripts must be mounted by both the
staging step and every step that sources from it, or this fires. Confirmed live
2026-08-06: an extraction that staged the script but only referenced the volume in
one step broke every destroy in production (7 failed deployments) until fixed.

**`check_step_arg_limits.py` also fails a step that prints the contents of `terraform.tfvars.json`** (`cat …tfvars`, `jq '.' …tfvars`): it holds every sensitive variable in plaintext and the build log is readable by the deployment's owner. Printing key names (`jq keys`) is fine.

**Never put state JSON, tfvars or plan files in a log, an upload or an archive** (#1098, #1106). Destroy uploads only a value-free inventory made by `scripts/redact_state_json.sh` (nothing is uploaded if redaction fails); every deployment archive `tar` excludes `terraform.tfvars.json`, `.terraform`, `tfplan*` and `*.tfplan`. Keep both when you touch these steps.

**Other load-bearing pipeline details** (#1092, #1093, #1098):
- Create and update run the `-refresh-only` apply only when the module has a `kubernetes_ready` output; otherwise the next plan refreshes state itself.
- Clones are `git clone --depth 1`. Destroy's first attempt passes `-refresh=false` when the reconcile refresh before it succeeded.
- The provider cache in GCS was removed (#1093); every `init` downloads providers.
- Create and update export `RAD_RUN_TOKEN` (the build id, written to `/workspace/.rad_run_token`; each apply retry gets a new one). It exists for modules whose "run on every apply" trigger keys on it instead of `timestamp()` (partner-modules' `App_CloudRun/run_token.tf`); no module in this repo reads it yet.

**After editing anything under `rad-ui/automation/`, run `bash scripts/ci-local.sh --only cloudbuild-args --only pipeline-scripts`.** The second section runs `bash -n` on every script and every `scripts/*_test.sh`; add a case to the matching `_test.sh` when you change a script's behaviour.

**An invalid build produces no logs.** `gcloud builds log <id>` shows nothing;
the reason is in `statusDetail` on the build record — use
`gcloud builds describe <id> --format="value(status,statusDetail)"`.

**Create/update applies self-heal an orphaned resource instead of failing outright
on a flaky creation-wait.** `self_heal_orphaned_creates()` (in the extracted apply
scripts) triggers on `Error waiting for (creating|Create)`, `already own it`,
`Error 409:.*already exists`, or `Quota Preference with dimension.*already exist`:
the Terraform provider's
`Create()` doesn't call `SetId()` until its own wait-for-ready poll succeeds, so a
resource that was genuinely created in GCP but whose poll flaked leaves state with
no entry for it — the next apply then tries to create it again and hits `409 already
exists`. The self-heal `tofu import`s any planned-create
`google_sql_database_instance`/`google_container_cluster`/`google_storage_bucket`/`google_cloud_quotas_quota_preference`
by its live resource ID, re-plans, and retries the apply once if anything imported.
Scoped to those four resource types only — a different resource type failing the
same way still needs a manual `tofu import`.

Two details of that self-heal are load-bearing and easy to undo:
- **Addresses are matched inside nested modules, not just at the root.** The glob is
  `*google_storage_bucket.*` (leading wildcard), because a real address looks like
  `module.app_cloudrun.module.app_storage.google_storage_bucket.buckets["addons"]`.
  The required trailing dot is what keeps `google_storage_bucket_object` and
  `google_storage_bucket_iam_member` from over-matching.
- **`google_cloud_quotas_quota_preference` cannot be healed any other way.** Its name
  is a server-generated UUID that the config never knows, and the Cloud Quotas API has
  **no delete** — so "remove it and let Terraform recreate it" is not available. The
  self-heal instead lists live preferences under the parent and matches on
  `service` + `quota_id` + exact `dimensions` to recover the name, then imports
  `<parent>/locations/global/quotaPreferences/<name>`. No match means a real failure,
  not an orphan, and it is left alone.

**Create/update run a target-project preflight before `tofu plan`, and retry an apply ONCE only on an allowlisted transient failure.** `scripts/preflight_target_project.sh` checks, as the impersonated `resource_creator_identity`, that the project is visible and ACTIVE, billing is enabled, and the identity holds `serviceusage.services.enable`; a definitive problem prints one `RAD_PREFLIGHT_FAILED: <CODE>: <message + fix command>` line and fails the step (codes in the script header — the webapp matches on them). It skips when this build may create the project (`create_project`), and **fails open** on anything it cannot read — a false block is worse than the slow failure it replaces. Never run on destroy/purge. The apply budget is 2, but attempt 2 runs only when EVERY Error block matches `scripts/apply_retry_policy.sh` (Google 5xx/429, 409 concurrency, stale plan, SERVICE_DISABLED / IAM 403 only when THIS apply enabled the API / granted IAM). Provisioner errors (the Medusa Kaniko case), "already exists", quota and setIamPolicy-style denials are never retried. Add a signature there with a test case in `apply_retry_policy_test.sh`, never a broader regex.

The preflight's codes are `PROJECT_NOT_ACCESSIBLE`, `PROJECT_NOT_ACTIVE`, `BILLING_DISABLED` and `IAM_PERMISSION_MISSING` (the `fail` calls in the script are the contract); an undeterminable check prints `RAD_PREFLIGHT_WARNING:` and continues, a pass `RAD_PREFLIGHT_OK:`, a skip `RAD_PREFLIGHT_SKIPPED:`. `RAD_PREFLIGHT=off` in the step env disables it. **Renaming or adding a code here needs the matching rule in BOTH webapp copies and their shared fixture.**

**A topology swap that cycles the plan graph is recovered by a two-phase apply.**
`scripts/handle_plan_cycle.sh` runs only when the plan log contains `Error: Cycle`
(grep with `-a`, and against an ANSI-stripped log — Terraform colourises `Error:`
separately from the message, so a plain grep for the literal string matches nothing).
It re-plans once under `TF_LOG_CORE=debug` — deliberately **not** `TF_LOG=debug`, which
would also turn on provider logging and write secrets into the build log — to capture
the cycle's *edges*, since the error names only its members. It then applies the plan's
deletions first with `-target`, re-plans, and hands a now-acyclic plan back to the
caller. Two safety properties: only resource changes whose action is exactly
`["delete"]` are targeted (a replace, `["delete","create"]`, is excluded, so this
changes *when* something is destroyed, never *what*), and a `moved` instance must have
**both** its prior and new addresses targeted or OpenTofu refuses the targeted plan
outright. Phase 1 is `plan -destroy`, not `apply -target`.

**All four pipelines refuse to start while an older build for the same deployment is running** (`scripts/guard_concurrent_build.sh`, #1026). Two builds share one state file; on 2026-08-19 an update cleared a running create's lock as "stale" and both failed after 46 real resources. The guard lists `--ongoing` builds and matches the deployment id client-side (a server-side substitution filter took >150s). The oldest build wins, so two that start together don't refuse each other. It **fails closed**: if it cannot complete the check it stops the build (exit 2), and only after the check passes does it clear a leftover lock itself (`LOCK_PATH`). Keep the lock clear inside the guard, never before it.

**Purge no longer deletes the GCS deployment folder outright.** `cloudbuild_deployment_purge.yaml`
now reports the folder's size/file count and **retains** the Terraform state and
deployment files instead of `gsutil -m rm -r`-ing them — actual deletion moved to
`rad-automation`'s `deployment_cleanup` Phase 3, which runs after a soft-delete grace
period. This changes what "purge" means operationally: it no longer immediately frees
the GCS prefix, and a purge followed immediately by a re-deploy to the same
deployment ID will still find the old state/files present.

**The destroy pipeline decides "nothing to destroy" from state CONTENTS, never file
existence.** `backend.tf` and an empty state object are both written during
preparation, before anything is applied, so their presence proves nothing — an
earlier guard keyed on `backend.tf` refused a deployment whose state held
`serial: 1, resources: []`. It now derives the state path from `backend.tf`'s own
bucket/prefix and counts `.resources`: unreadable → refuse, 0 or absent → skip
Terraform and run the GCS cleanup, 1+ → refuse and name the orphaning risk.

**Destroy runs ONE attempt by default (`DESTROY_MAX_ATTEMPTS`, default 1) — do not
raise it to wait out a blocked destroy.** GCP frees Direct VPC Egress's
`serverless-ipv4-*` addresses 20–30 minutes after the owning Cloud Run services are
deleted, and a previous 6-attempt/300s-backoff budget sized to outlast that window
could not: one real destroy burned 39m3s of billed build time and still failed. Build
minutes cost money; an operator re-running the delete once the addresses have drained
does not. On that error signature the failure now names the cause and the wait.
The **GKE state repair is deliberately exempt** from the budget — when
`google_container_cluster` is destroyed before `kubernetes_namespace_v1`, the
provider falls back to `localhost:80` and every `kubernetes_*` destroy fails
`connection refused` *permanently*, so re-running would loop forever; it repairs
state and retries once, waiting for nothing. Fail-fast is right for what time fixes,
wrong for corrupted state.

**Because there is only one attempt, state is reconciled with reality BEFORE it — not
only before a retry.** A resource GCP has already removed but state still lists is
planned for deletion, and the provider answers 404. That is an error, not a no-op, so
the destroy fails; and because the failure changes nothing, every later attempt fails
identically and the deployment can never be deleted, billing a full build each time.
Confirmed live 2026-08-17: a destroy deleted three buckets at 23:29 and then ended at
23:32 on three `Error 404: The specified bucket does not exist., notFound` for those
same buckets. Reconciling only before a *retry* was dead code once the budget dropped
to one attempt.

## Standalone Lab Scripts (`scripts/gcp-istio-*`)

`scripts/gcp-istio-traffic/gcp-istio-traffic.sh` and
`scripts/gcp-istio-security/gcp-istio-security.sh` are menu-driven bash demos
of Istio, independent of `modules/Istio_GKE` — neither is invoked by the
module. Both share a `MODE` (preview/create/delete, set once via option `0`)
and a `.env` file re-sourced at the top of every step. See `SKILLS.md` §10 for
the full pattern; the traps below are easy to reintroduce when editing either
script.

**`.env` is rewritten wholesale, not appended to, at several points** — the
initial bootstrap before the menu loop starts, and inside option `0`'s
create/delete branches (once per script). A new persisted variable
(`ISTIO_MODE` is the current example) must be added to **every** one of those
`cat <<EOF > $PROJDIR/.env` heredocs, pinned to its current value
(`${ISTIO_MODE:-sidecar}`), or the next time a user re-runs option `0` — a
normal, README-documented action for switching projects — the rewrite
silently drops it back to unset.

**Steps that reset the namespace to hand the next step a clean slate must
reapply the active mode, not a hardcoded one.** `gcp-istio-security.sh`'s
steps `6` and `8` both delete-and-recreate `$APPLICATION_NAMESPACE` at their
end. Before ambient mode existed this could hardcode
`istio-injection=enabled` safely; now it must branch on `$ISTIO_MODE` and, for
ambient, redeploy the waypoint (`istioctl waypoint apply`) — the namespace
recreate destroys it too, since it's namespaced. Get this wrong and ambient
mode silently reverts to sidecar with no error.

**Gateway API cannot express everything the legacy Istio API can.** Both
scripts use Gateway API (`Gateway`/`HTTPRoute`) for ingress and traffic
mirroring — `HTTPRoute` has a native `RequestMirror` filter and can attach
directly to a `Service` via `parentRefs` for east-west routing with no
`Gateway` needed. But `HTTPRoute.backendRefs` point at distinct Services, not
`DestinationRule`-style label subsets, and there is **no Gateway API
equivalent for fault injection** (upstream declined to add one:
istio/istio#54196) **or circuit breaking**. Subset/version routing, fault
injection, circuit breaking, and egress TLS stay on
`VirtualService`/`DestinationRule` in both scripts — do not try to force
these onto Gateway API.

**Ambient mode `AuthorizationPolicy` L7 rules fail closed, not open, when
attached with `selector`.** ztunnel is L4-only; any L7 rule (method/path
match) needs both a waypoint proxy deployed for the destination *and* the
policy attached via `targetRefs` pointing at a `Service`/`Gateway` rather
than a workload `selector`. A `selector`-attached L7 policy under ambient
silently becomes deny-everything — `kubectl get authorizationpolicy` gives no
hint anything is wrong. `gcp-istio-security.sh` step `8`'s examples are
`selector`-based and correct for their own always-sidecar namespaces; step
`9` exists specifically to demonstrate this failure and the `targetRefs` fix
side by side.

**`ISTIO_VERSION` has no single source of truth.** `modules/Istio_GKE`'s
`istio_version` Terraform variable default and each script's hardcoded
`ISTIO_VERSION` in its `.env` bootstrap are three independent values. This
repo has already shipped the drift once — the module moved off an EOL Istio
version while both scripts stayed behind until a follow-up commit synced
them. When bumping the default Istio version, grep for `ISTIO_VERSION=` and
`istio_version` across `modules/`, `scripts/`, and `docs/` and update every
hit.

## Working in This Repo with Claude Code

**Instruction files.** This file is the source of truth. `AGENTS.md` is a pointer for other tools. Module rules: `SKILLS.md` (implementation guide) and `.agent/skills/module-conventions/SKILL.md` (binding conventions; the commands below check against it). `.agent/skills/` (Antigravity's format, used occasionally) also holds `repository-context`, `gke-application-modules`, `attached-cluster-modules` and generic Google Cloud skills. If any of them conflicts with this file, this file wins; fix the other one.

**Slash commands** (`.claude/commands/`): `/add-module`, `/audit-module <Module>`, `/check-conventions`, `/security-scan [Module]`, `/add-docs [Modules]`, `/sync-docs`, `/deploy-test [Modules]` (deploys into a disposable test project you name, never into the RAD platform). Troubleshooting notes live in `docs/dev/troubleshooting.md`.

**Hooks** (`.claude/settings.json`):
- PreToolUse `Edit|Write` → `.claude/hooks/scan_secrets.py`: blocks a hardcoded credential.
- PostToolUse `Edit|Write` → `.claude/hooks/fmt_tf.py`: runs `fmt` on the edited `.tf` file.
- Stop → `.claude/hooks/check_conventions_hook.py`: runs `check_conventions.py` on modules with uncommitted `.tf` changes and blocks on a `FAIL` there.

The hook commands use `"$CLAUDE_PROJECT_DIR/.claude/hooks/..."`, so they work from any directory, including after a `cd modules/X`. Keep new hooks in that form.

## How work is done

- **Branches and commits:** work on a branch (a worktree if other sessions share the checkout). Commit messages are conventional (`fix(VMware_Engine): …`, `docs(claude-md): …`, `perf(pipeline): …`); the squash merge appends `(#N)`.
- **Before you merge:** run the `ci-local.sh` sections for what you changed (see CI above) and paste the summary into the PR.
- **Merging (the one way):** `gh pr merge <n> --squash --admin`. `--admin` is needed because branch protection asks for a review and CI is manual-only, so nothing else gates the merge.
- **Deploying:** the Cloud Build pipelines read their YAML from `main` at trigger time, so a merge to `main` is live on the next platform build. The owner deploys and runs anything against the RAD platform or production; an agent only verifies read-only (`gcloud builds describe`, logs). `/deploy-test` is for a disposable test project the user names.
- **Docs site:** `docs/modules/*.md` and `docs/labs/*.md` are published to docs.radmodules.dev by a manual per-page sync in the sibling `rad.github.io` repo (its SKILL.md §11). Source pages carry no YAML front matter. `docs/dev/` is internal and is not published.
- **Dependabot provider PRs** widen a provider's upper bound (`< 8.3` …). Before merging one, run `tf-validate`/`tf-test` for the affected modules; the new ceiling is untested until someone deploys.
- `README.md`, `CHANGELOG.md` and `LICENSE` at the root are upstream OpenTofu files, not this project's docs.

### `VMware_Engine` destroy and create timing

- Destroy deletes the private cloud **before** its network peering (#1067): deleting the peering while the cloud exists fails with `Error code 13, an internal error has occurred`, forever. `private_cloud.tf` depends on the peering to get that order; keep it. `deletion_delay_hours = 0` (with `send_deletion_delay_hours_if_zero`) avoids the API's 3-hour default delay and needs `google >= 5.39`.
- The private cloud's create timeout is 240m (#1066): real creates took 2h43m and 2h56m. A timeout fails the apply while GCP keeps building the cloud outside state.

## Naming limits and shared-resource races (2026-08-20)

> **Scope: these incidents happened in the sibling `partner-modules` catalogue, not
> here.** `Services_GCP`, `Project_GCP`, `App_GKE` and `App_Common` are modules of that
> repo (`../partner-modules/modules/`); none exists under this repo's `modules/`. The
> *lessons* are repo-agnostic and are recorded here because both catalogues are worked
> on together — but do not act on the concrete limits below as if they bound this repo.
> In particular, `tenant_id` here is declared by six modules (`Bank_GKE`,
> `Container_Migration`, `Istio_GKE`, `MC_Bank_GKE`, `Migration_Center`,
> `VMware_Engine`) as platform metadata and is **read by no resource in any of them**,
> so its `1-20` validation is not the bug described below. rad-modules' own service
> accounts use fixed `account_id`s (`gke-sa`, `gke-standard-sa`) that no variable feeds.

**A length rule must be derived from the TIGHTEST consumer of the name, not the most visible one (2026-08-20).** `tenant_id` was validated at 1-20 characters and failed MID-APPLY with `INVALID_ARGUMENT: The account ID "..." does not have a length between 6 and 30`, from a local-exec provisioner, after the project and its IAM already existed. A precondition guarding Cloud Run service names at 63 characters already existed, was correct, and would have admitted every value that failed.

Every service account is named `<role>-sa-<tenant_id><8-char tenant hash>`. The longest role prefix is `clouddeploy-sa-` (15 chars, `Services_GCP/sa.tf`, `count = 1`, so it exists for every tenant), against GCP's 30-character `account_id` cap:

```
15 + len(tenant_id) + 8 <= 30   =>   len(tenant_id) <= 7
```

Same omission found in `gke_cluster_name_prefix` — character class present, length absent, against GKE's 40-char cluster name (`prefix-<i>-<tenant><hash>`, so <= 21) — and in `Project_GCP.project_id`, which had NO validation while its own description stated the rule verbatim. **When adding a name-shaped variable, find every attribute the name reaches and take the smallest limit.** Deliberately NOT bounded: `sql_instance_name`, `nfs_volume_name`, `static_ip_name`, `firestore_database_id` all land in 63-character sinks behind short prefixes, and a speculative rule on a field nobody has broken is a future false refusal.

**Anything TENANT-SHARED is created concurrently, so create it idempotently.** `cloudrun-sa-`/`cloudbuild-sa-`/`gke-sa-` are named from the tenant prefix and shared by every module deployed into that tenant. The provisioner was `describe && exit 0` then `create` — a TOCTOU. Three CloudRun apps launched into one tenant within a second of each other on 2026-08-20; one won and the other two died on "already exists", having done nothing wrong. **"Already exists" IS the desired end state**: let the create fail and treat only a STILL-ABSENT resource as fatal, the same resolution `App_Common/modules/app_db_clients` already used for its shared staging bucket.

**A `count`/`for_each` gate that is UNKNOWN at plan is a different failure from one that is `false`.** `App_GKE` gates its Kubernetes resources on data sources readable only once the cluster exists, documented as a two-apply pattern — which works when the gate resolves to `false` and the first apply merely skips them. When the cluster does not exist at all the gate is *unknown*, Terraform refuses to plan `count` on it, and the build dies in PLAN having created nothing — so a retry reproduces it exactly and it cannot self-heal. Open as at 2026-08-20; deploy `Services_GCP` into the target project first.
