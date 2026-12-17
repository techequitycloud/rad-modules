---
name: module-conventions
description: The single module spec for rad-modules — binding conventions (file layout, variables.tf and UIMeta, provider auth, the local-exec injection rule, API enablement, outputs, docs) plus the implementation reference (per-module files, provider versions, UIMeta groups, outputs, running modules). Load before adding or changing any module under modules/.
---

# Module Conventions (rad-modules module spec)

This is the one module spec. It replaces the root `SKILLS.md` and the older `.agent/skills/module-conventions/SKILL.md` (now a pointer here). `CLAUDE.md` wins any conflict. The module catalogue table is in `CLAUDE.md`; troubleshooting is in `docs/dev/troubleshooting.md`; the standalone Istio lab scripts are in `docs/dev/lab-scripts.md`; pipeline internals are in `docs/dev/pipelines.md`.

Every module under `modules/` is an independent OpenTofu root module: no shared foundation module, no symlinks, no cross-module dependency. Deviating from these conventions breaks `rad-launcher` variable validation or the RAD UI rendering. `/audit-module`, `/check-conventions` and `scripts/check_conventions.py` check against this file.

## Repository context

- `rad-launcher/` — `radlab.py` is a Python CLI that wraps OpenTofu/Terraform for interactive module deployment from a workstation or Cloud Shell.
- `rad-ui/automation/` — Cloud Build YAML files (`cloudbuild_deployment_{create,destroy,purge,update}.yaml`) used by the RAD platform UI, `check_step_arg_limits.py` (step-arg cap, volume reuse and tfvars-dump linter), and `scripts/` — step logic extracted out of the YAML plus a `*_test.sh` self-test for most helpers. `ls rad-ui/automation/scripts/` is the current list; `docs/dev/pipelines.md` explains them.
- `scripts/` — standalone helper shell scripts grouped by topic (`gcp-istio-security/`, `gcp-istio-traffic/`, `gcp-cr-mesh/`, `gcp-m2c-vm/`, `gcp-ge-cymbal/`, `gcp-ge-deploy/`, `gcp-cxas-scrapi/`). Each subdirectory contains a single `.sh` script and a `README.md`. The top level also holds the repo checks `check_conventions.py` (module conventions, run by `convention-check.yml`), `check_docs_published.py` (every module's guides reach docs.radmodules.dev, run by `docs-published.yml`) and `ci-local.sh` (runs every workflow's checks locally; `validate_all_modules.sh` is the older sweep it supersedes). These are not called by any Terraform module; they are hand-run by engineers for lab exercises or operational tasks.
- `docs/labs/` — centralized lab guides for all modules (e.g. `docs/labs/Istio_GKE.md`). This is the canonical location for all step-by-step lab guides; there are no `LAB_GUIDE.md` files inside module directories.
- `docs/modules/` — per-module deep dives (all nine modules), published to docs.radmodules.dev.
- `docs/dev/` — internal notes (pipelines, troubleshooting, lab scripts, naming limits); not published. There are no other `docs/` directories.
- Top-level `README.md` and `CHANGELOG.md` are upstream OpenTofu documents, not project documentation.

## Directory Layout

A module directory looks like this (`Bank_GKE` shown as the canonical multi-file example; `AKS_GKE` and `EKS_GKE` are simpler):

```
modules/<Module_Name>/
├── README.md              # Short summary + Usage + Requirements/Providers/Resources/Inputs/Outputs tables
├── tests/                 # Module test fixtures (the long-form deep dive lives at docs/modules/<Module_Name>.md, NOT inside the module)
├── main.tf                # Locals, random_id, data.google_project, google_project_service.enabled_services
├── variables.tf           # All inputs, annotated with UIMeta tags (see below)
├── versions.tf            # OR provider.tf — required_providers + required_version
├── provider-auth.tf       # OR provider.tf — google / azurerm / aws provider config
├── network.tf             # VPC / subnet / firewall / NAT
├── <feature>.tf           # e.g. gke.tf, asm.tf, hub.tf, deploy.tf, glb.tf, mcs.tf, istiosidecar.tf
├── outputs.tf             # deployment_id + project_id at minimum
├── manifests/             # or templates/ — static or templated Kubernetes YAML
└── modules/               # optional, nested module-local helpers (not cross-module)
    └── <helper>/
        ├── main.tf
        ├── variables.tf
        └── ...
```

Rules:

- **No symlinks.** Modules do not share TF files. If `Bank_GKE` and `MC_Bank_GKE` need similar `asm.tf`, each has its own copy.
- **Nested modules** (e.g. `modules/AKS_GKE/modules/attached-install-manifest/`) are scoped to one parent module only; they must not be referenced from other modules in the repo.
- **Kubernetes templates** live under `manifests/` (raw YAML) or `templates/` (Go-template `.yaml.tpl` rendered by `templatefile(...)`). Pick one per module based on whether any values are substituted. `MC_Bank_GKE` is the only module that actually renders templates (`manifests.tf` writes `templates/*.yaml.tpl` out to `manifests/` via `local_file`); the `templates/` and `manifests/` directories in `Istio_GKE` and the `templates/` directory in `Bank_GKE` are **unreferenced by any `.tf` file** and have been since those modules' initial commits. Don't copy a pattern out of them assuming it is live.
- **License header**: every `.tf` file should begin with the Apache 2.0 block-comment header. Copy it from a neighbouring file when creating a new one. Three existing `versions.tf` files (`Bank_GKE`, `Migration_Center`, `VMware_Engine`) currently lack it, which is why `scripts/check_conventions.py` reports a missing header as WARN rather than FAIL.
- **Naming**: files are lowercase with hyphens (`provider-auth.tf`), module directory names are `PascalCase_WithUnderscores`, HCL resource names are `snake_case`.

### Per-module files


| Module | Additional/replacement files |
|---|---|
| `Bank_GKE` | `asm.tf` (Cloud Service Mesh via GKE Hub), `deploy.tf` (downloads Bank of Anthos tarball and applies manifests), `hub.tf` (fleet membership), `glb.tf` (global load balancer IP), `monitoring.tf` (SLOs). Its `templates/*.yaml.tpl` are present but unreferenced — see the note above |
| `MC_Bank_GKE` | `asm.tf`, `deploy.tf`, `hub.tf`, `glb.tf`, `mcs.tf` (MCI/MCS destroy cleanup), `manifests.tf` (renders templates → `manifests/`), `manifests/`; `deploy.tf` uses `for_each` over all clusters — ConfigMaps and Services are applied to every cluster, while DB StatefulSets (`accounts-db.yaml`, `ledger-db.yaml`) are applied to `cluster1` (primary) only; non-primary clusters connect to the databases via MCS |
| `AKS_GKE` | `provider.tf` (direct provider config, no impersonation wrapper), no `versions.tf`, no `network.tf` (the module creates no Azure VNet; AKS uses its managed default networking), nested `modules/attached-install-manifest/` and `modules/attached-install-mesh/` (Helm-based installers) |
| `EKS_GKE` | `provider.tf`, `vpc.tf` (AWS VPC), `iam.tf` (AWS IAM roles for EKS), same nested `modules/` as AKS_GKE |
| `VMware_Engine` | `private_cloud.tf` (GCVE private cloud), `network_peering.tf` (VPC ↔ VMware Engine Network peering), `network_policy.tf` (internet/external IP access), `firewall.tf` (VPC firewall rules), `jump_host.tf` (Windows Server 2022 VM), `vcenter_credentials.tf` (reset and retrieve vCenter solution user credentials via `null_resource`), `vmware_network.tf` (VMware Engine Network), `vpc.tf` (peer VPC), `cleanup.tf` (best-effort destroy cleanup) |

### Nested submodules

`AKS_GKE/modules/` and `EKS_GKE/modules/` contain two inner Terraform modules:

- `attached-install-manifest` — Renders and applies the GKE Connect agent bootstrap manifest via Helm. Called automatically by the parent module after the cluster is registered as a GKE Attached Cluster.
- `attached-install-mesh` — Optional Anthos Service Mesh installer. **Not called automatically** by the parent; invoke it from your own root module if you want ASM on the attached cluster.

## variables.tf Structure

Variables are organized into numbered sections using `// SECTION N:` or `# SECTION N:` comments. The ordering below is the established convention:

```
# SECTION 1: Deployment   → module_description, module_dependency, module_services,
#                           credit_cost, require_credit_purchases, enable_purge,
#                           public_access, deployment_id, resource_creator_identity,
#                           trusted_users, enable_services
# SECTION 2: Project      → project_id
# SECTION 3: Network      → create_network, network_name, subnet_name, ip_cidr_ranges, ...
# SECTION 4: Cluster      → create_cluster, cluster_name_prefix, k8s_version, release_channel, ...
# SECTION 5: IAM / Creds  → client_id/tenant_id/subscription_id/client_secret (Azure),
#                           aws_access_key/aws_secret_key (AWS)
# SECTION 6+: Feature-specific (e.g. service mesh, config management, application)
```

> **`enable_services` belongs in group 0 (SECTION 1: Deployment).** Place it at the end of the Deployment section (order=109) so the API-enabling toggle is grouped with other platform-level deployment controls rather than with project-specific inputs. Use `{{UIMeta group=0 order=109 }}`.

Not every module needs every section — `AKS_GKE` has no dedicated network section because AKS manages its own VNet, and `Istio_GKE` merges IAM into cluster setup. The numbering should still follow this order wherever the section is present.

### Every Module Ships These Ten Standard Variables

The variables below exist in nearly every module and must keep their exact names, types, and defaults. `rad-launcher` looks for them; the RAD UI renders them in a standard panel. Two carry documented exceptions: `trusted_users` is Kubernetes-specific and is deliberately omitted by `Container_Migration`, `Gemini_Enterprise`, `Migration_Center` and `VMware_Engine`, and `enable_services` is omitted by `AKS_GKE`, `EKS_GKE` and `Migration_Center`. Three further variables belong in the same group-0 panel: `module_documentation` (docs URL) and `shared_users` (platform-only visibility list), declared by all nine modules, and `enable_rad_gcpproject` (`bool`, default `false`, `{{UIMeta group=0 order=110 }}`), declared by eight — every module except `Istio_GKE`. Setting it `false` hides the "GCP Project on RAD" option so the module can only be deployed into a customer's own GCP project; each module's description names the specific APIs the RAD-managed tier policies deny that make it necessary (e.g. `vmwareengine`/`vmmigration` for `VMware_Engine`, `modelarmor`/`aiplatform` for `Gemini_Enterprise`, fifteen Anthos/mesh/multi-cluster APIs for `MC_Bank_GKE`). Keep that list in step with the module's `default_apis`. `scripts/check_conventions.py` enforces this list at WARN level; run it before opening a PR.

| Variable | Type | Default | Notes |
|---|---|---|---|
| `module_description` | `string` | module-specific text | Shown in catalog |
| `module_dependency` | `list(string)` | e.g. `["GCP Project"]` | Deploy order |
| `module_services` | `list(string)` | e.g. `["GCP","GKE",...]` | UI tags |
| `credit_cost` | `number` | `0` | Platform credits; every module in this repo currently ships `0` |
| `require_credit_purchases` | `bool` | `false` | |
| `enable_purge` | `bool` | `true` | |
| `public_access` | `bool` | `true` | Catalog visibility |
| `deployment_id` | `string` | `null` | 4-char suffix; `null` ⇒ auto |
| `resource_creator_identity` | `string` | `"rad-module-creator@tec-rad-ui-2b65.iam.gserviceaccount.com"` | Impersonated SA |
| `trusted_users` | `list(string)` | `[]` | Cluster-admin emails |

`trusted_users` should carry the duplicate-and-whitespace validations from `AKS_GKE/variables.tf`; copy them when adding to a new module.

**`enable_rad_gcpproject` (group 0, order 110, `bool`, default `false`) opts a module out of RAD-managed projects entirely.** Eight of the nine modules declare it — every one except `Istio_GKE` — and all default it to `false`, which hides the "GCP Project on RAD" option so the module can only be deployed into a customer's own GCP project. The reason is always the same shape: the module enables APIs the RAD-managed tier policies deny, and the variable's description names them (`containerregistry` for `Container_Migration`; `migrationcenter` for `Migration_Center`; `modelarmor`/`aiplatform` for `Gemini_Enterprise`; `vmwareengine`/`vmmigration` for `VMware_Engine`; 7 Anthos/fleet APIs for `AKS_GKE` and `EKS_GKE`; 9 for `Bank_GKE`; 15 for `MC_Bank_GKE`). If you change a module's `default_apis`, re-check that description — it is the only place the denial reason is recorded.

### UIMeta Tags

Every variable description ends with a `{{UIMeta ...}}` tag (inside the description string, not a comment) that drives UI rendering. **A variable with no tag at all has no group and renders VISIBLE** — group 0 is stripped and everything else is shown, so missing metadata fails open rather than closed. Platform-injected values need an explicit `group=0`.

```hcl
variable "region" {
  description = "GCP region where the GKE cluster ... Defaults to 'us-central1'. {{UIMeta group=1 order=103 }}"
  type        = string
  default     = "us-central1"
}
```

(The input is named `region`, never `gcp_region` — see the standard-variable list above. And it carries **no** `updatesafe`: changing the region relocates every regional resource.)

Parameters:
- `group=N` — UI panel grouping, corresponding loosely to SECTION (0=Deployment, 1=Project, 2=Network, etc.).
- `order=NNN` — sort order within the group. Gaps are fine; leave room to insert new variables.
- `updatesafe` — **presence flag**, not a key=value. Include it for variables that can change in place without recreating the module (e.g. `trusted_users`, `resource_creator_identity`, `tenant_id`, cloud credentials, node-pool sizing). Omit it for variables that force replacement (e.g. cluster names, name prefixes, network CIDRs, `project_id`, and every region variable — `region`, `gcp_location`, `azure_region`, `aws_region`).

  **Its ABSENCE is what the platform acts on, as of 2026-08-19.** An unflagged field raises a *"this update will destroy project resources"* confirmation when edited on an existing deployment, and is rendered read-only when the admin setting **Enforce Update Safe** is on. Until then the webapp's matcher looked for a token no module writes, so the flag had never been read by anything and wrong flags accumulated unchecked — `region` carried it in most modules across both catalogues.

  The asymmetry settles any doubtful case: an over-generous flag is a **silent data-loss path** (it tells the user an edit is safe when it will replace the resource), while omitting it costs a needless warning. **When in doubt, leave it off.** Two traps beyond "forces replacement": a variable that appears in a resource's `count`/`for_each` **condition** gates that resource's existence, so turning it off destroys it; and a comparison against a **literal** (`var.mode == "custom"`) is a mode switch that destroys on any change, whereas a comparison against **emptiness** (`!= ""`, `!= null`, `length(...) > 0`) only destroys when the value is cleared — the latter keeps the flag. Verify with `../rad-automation/scripts/check_updatesafe_flags.py` (sibling repo).

- `notradmanaged` — presence flag. **Removes the variable from the deploy form** when the deployment lands in a RAD-managed project (RAD's own organisation, tier folders, RAD's billing account), and reverts it server-side on update; a customer's own project keeps it. Tag anything that lets the tenant reach past their own project into RAD's organisation — writing an org-scoped resource (`google_access_context_manager_*` has one access policy per ORG; `google_scc_notification_config`), or federating an external identity inward (Workload Identity Federation is project-scoped yet grants an arbitrary external CI system a standing foothold). **The module default must be benign**, because the server reverts a tagged variable to it: a `true` default switches the feature on for every RAD-managed deployment.

Sensitive credentials (`client_secret`, `aws_secret_key`, etc.) must also set `sensitive = true` on the variable itself — the UIMeta tag alone does not mark them secret.

### Description Copy Style

Variable descriptions are one flowing paragraph and follow this shape:

> `[What it is / effect] [Format or example] [Default] [Consequences of change]. {{UIMeta ... }}`

Example: `"Kubernetes version to deploy on the AKS cluster, specified as major.minor (e.g. '1.34'). Must be a version currently supported by AKS in the selected azure_region. The patch version is managed automatically by AKS. Defaults to '1.34'. {{UIMeta group=4 order=403 updatesafe }}"`

Keep this style when editing — the RAD UI shows the description verbatim in tooltips.

### UIMeta groups per module

All input variables carry a `{{UIMeta group=N order=M }}` annotation at the end of their `description`. The platform UI uses these to group and order inputs on the deployment form. The sectioning convention used across GKE-based modules:

| Group | Section | Variables |
|---|---|---|
| 0 | Provider / Metadata | `module_description`, `module_documentation`, `module_dependency`, `module_services`, `credit_cost`, `require_credit_purchases`, `enable_purge`, `public_access`, `shared_users`, `resource_creator_identity`, `trusted_users`, `deployment_id`, `enable_services`, and — in the eight modules that declare it — `enable_rad_gcpproject` (order 110) |
| 1 | Main | `project_id`, `tenant_id`, `region` |
| 2 | Network | `create_network`, `network_name`, `subnet_name`, `ip_cidr_ranges` |
| 3 | GKE | `create_cluster`, `gke_cluster`, `release_channel`, `pod_cidr_block`, `service_cidr_block` |
| 4 | Features | `istio_version`, `install_ambient_mesh` |
| 0 | Application (source comment says `// SECTION 6`, but the UIMeta tag is group 0) | `deploy_application` (`{{UIMeta group=0 order=601 }}`) |

Two variables in the same `// SECTION 3` block are tagged **group 0**, not group 3:
`pod_ip_range` (`order=304`) and `service_ip_range` (`order=306`), while their
immediate neighbours `pod_cidr_block` (305) and `service_cidr_block` (307) are tagged
group 3. Nothing marks the two as metadata; the pairing with their own CIDR variables
makes this look like a typo rather than intent, and the effect is that the platform
renders the two secondary-range *alias names* in the metadata panel, away from the
CIDRs they name. Recorded as observed, not corrected — changing a UIMeta group moves a
field on the deploy form for every existing deployment.

`VMware_Engine` uses a different group structure reflecting its domain:

| Group | Section | Variables |
|---|---|---|
| 0 | Provider / Metadata | (same as above, including `enable_services`) |
| 1 | Main | `project_id`, `region`, `zone` |
| 4 | Private Cloud | `management_cidr`, `private_cloud_type`, `node_type_id`, `node_count` |
| 5 | Network Peering | `create_vpc` |
| 6 | Network Policy | `edge_services_cidr`, `enable_internet_access`, `enable_external_ip` |
| 7 | Firewall Rules | `create_default_firewall_rules`, `internal_traffic_cidr` |
| 8 | Jump Host | `create_jump_host`, `jump_host_machine_type`, `jump_host_boot_disk_size_gb`, `jump_host_subnetwork` |
| 9 | vCenter Credentials | `reset_vcenter_credentials`, `vcenter_solution_user` |

`AKS_GKE` consolidates its main configuration (project, Azure credentials, region/location) into group 1 and cluster-specific settings into group 4; it has no group 2 or 3. `EKS_GKE` does not follow that shape — it uses groups 0, 1, 2 and 3, with no group 4.

### Variables that carry `updatesafe` today

As of 2026-08-19 only these variables carry `updatesafe`, and the list is the reference for what "safe" means in practice:

| Variable | Modules |
|---|---|
| `resource_creator_identity` | all 9 |
| `trusted_users` | the 5 that declare it (`AKS_GKE`, `Bank_GKE`, `EKS_GKE`, `Istio_GKE`, `MC_Bank_GKE`) |
| `tenant_id` | the 6 that declare it |
| Azure credentials + sizing (`client_id`, `client_secret`, `azure_tenant_id`, `subscription_id`, `node_count`, `k8s_version`, `platform_version`, `vm_size`) | `AKS_GKE` |
| AWS credentials, CIDRs, AZs and node-group sizing (`aws_access_key`, `aws_secret_key`, `vpc_cidr_block`, `public_subnet_cidr_blocks`, `private_subnet_cidr_blocks`, `subnet_availability_zones`, `platform_version`, `k8s_version`, `node_group_{desired,max,min}_size`) | `EKS_GKE` |
| `aws_access_key_id`, `aws_secret_access_key` | `Migration_Center` |
| `model_armor_confidence` | `Gemini_Enterprise` |

**No `region`-family variable carries it any more** — `region`, `gcp_location`, `azure_region` and `aws_region` were all stripped, along with `cluster_name_prefix` and `enable_public_subnets`. A region change relocates every regional resource.

The `module_documentation` variable (group 0, order 1) holds a URL to the module's external documentation and is displayed in the platform UI as a help reference. Every module must include it.

## Provider Authentication

Two patterns exist; pick based on whether the module touches Google APIs that must run as the impersonated service account.

### Pattern A — Direct provider (used by `AKS_GKE`, `EKS_GKE`)

Single `provider.tf` with all required providers and a direct `provider "google"` block. No impersonation — authentication comes from the caller's Application Default Credentials / Cloud Build service account.

```hcl
# provider.tf
terraform {
  required_providers {
    google  = { source = "hashicorp/google",  version = ">=5.0.0" }
    azurerm = { source = "hashicorp/azurerm", version = "~> 4.0" }
    helm    = { source = "hashicorp/helm",    version = "~> 2.0" }
    random  = { source = "hashicorp/random",  version = "3.9.1" }
  }
  required_version = ">= 0.13"
}

provider "google" { project = var.project_id }
provider "azurerm" {
  features {}
  tenant_id = var.azure_tenant_id
  client_id = var.client_id
  client_secret = var.client_secret
  subscription_id = var.subscription_id
}
```

### Pattern B — Impersonated provider (used by `Bank_GKE`, `MC_Bank_GKE`, `Istio_GKE`, `Container_Migration`, `Gemini_Enterprise`, `Migration_Center`, `VMware_Engine`)

Split `versions.tf` (provider requirements only) + `provider-auth.tf` (runtime auth via service-account impersonation). This is required when the module provisions GCP resources that require a specific owner.

```hcl
# provider-auth.tf — impersonation pattern, copy verbatim
provider "google" {
  impersonate_service_account = length(var.resource_creator_identity) != 0 ? var.resource_creator_identity : null
}

provider "google-beta" {
  impersonate_service_account = length(var.resource_creator_identity) != 0 ? var.resource_creator_identity : null
}
```

If a new module needs `google-beta`, it must use Pattern B so the beta provider also gets the impersonated token.

### Provider versions (`versions.tf` / `provider.tf`)

Pins required providers and `required_version`. The set of pinned providers differs per module:

| Module | Pinned providers | `required_version` |
|---|---|---|
| `Istio_GKE` | `google` (>= 5.0), `google-beta` (>= 5.0), `kubernetes` (>= 2.23) | `>= 1.3` |
| `Bank_GKE` | `google` (>= 5.0), `kubernetes` (>= 2.23), `kubectl` (gavinbunney/kubectl >= 1.14), `time` (>= 0.9), `http` (>= 3.0) | `>= 1.3` |
| `MC_Bank_GKE` | `google` (>= 5.0), `google-beta` (>= 5.0), `kubernetes` (>= 2.23) | `>= 1.3` |
| `VMware_Engine` | `google` (>= 5.39, < 8.3), `random` (>= 3.0), `null` (>= 3.0), `external` (>= 2.0) | `>= 1.3` |
| `Container_Migration` | `google` (>= 5.0, < 8.3), `random` (>= 3.0), `null` (>= 3.0) | `>= 1.3` |
| `Migration_Center` | `google` (>= 5.0, < 8.3), `aws` (>= 5.0, < 6.65), `random` (>= 3.0), `null` (>= 3.0), `tls` (>= 4.0) | `>= 1.3` |
| `Gemini_Enterprise` | `google` (>= 7.19, < 8.3), `google-beta` (>= 7.19, < 8.3), `random` (>= 3.0, < 4.0), `null` (>= 3.0, < 4.0) | `>= 1.3` |
| `AKS_GKE` | No top-level `versions.tf` — pinned instead in `provider.tf`: `azurerm` (~> 4.0), `google` (>= 5.0.0), `helm` (~> 2.0), `random` (3.9.1) | `>= 0.13` |
| `EKS_GKE` | No top-level `versions.tf` — pinned instead in `provider.tf`: `aws` (>= 4.5.0), `google` (>= 5.0.0), `helm` (~> 2.0), `time` (~> 0.9) | `>= 1.3` |

Providers that are used but not explicitly pinned (e.g. `random`, `null`) are downloaded at the version OpenTofu/Terraform selects automatically. `Istio_GKE`, `MC_Bank_GKE`, `Bank_GKE`, `VMware_Engine`, `Container_Migration`, and `Migration_Center` configure a `google-beta` provider block in `provider-auth.tf`, but none currently assign resources to it explicitly. `Gemini_Enterprise` is the exception: it pins `google-beta` and uses it for `google_project_service_identity.discoveryengine`. `Istio_GKE` and `MC_Bank_GKE` explicitly pin `google-beta` in `versions.tf` (alongside `google`) even though no resources use it.

**An unbounded lower-bound constraint (`>= X.Y.Z` with no upper bound) is a live risk.** `.terraform.lock.hcl` is gitignored repo-wide, so every `tofu init` (CI, the Cloud Build pipelines, any manual run) re-resolves providers from the constraint string alone. `AKS_GKE`'s `azurerm = ">=3.17.0"` resolved 5.0.1, where `node_provisioning_profile` became a required block, and failed `validate`; pinning `"~> 4.0"` fixed it. Still unbounded, per the table above: `google` in `Istio_GKE`, `Bank_GKE`, `MC_Bank_GKE`, `AKS_GKE` and `EKS_GKE`, `google-beta` in `Istio_GKE` and `MC_Bank_GKE`, and `aws` in `EKS_GKE`. The other four modules are bounded `< 8.3` by dependabot, which tracks the latest release, not a tested one. When adding or reviewing a `required_providers` block, use `~>` (or an explicit `< N.0.0`) matched to the major version the module was written against. Re-read `versions.tf`/`provider.tf` before quoting a constraint; this table can drift.

## Post-Provisioning Scripts (`null_resource` + `local-exec`)

Anything Terraform cannot express (CLI installs, manifest applies, readiness polls) runs in a `null_resource` `local-exec`. These scripts run in Cloud Build as the platform identity, so they are a code-execution surface.

**Hard rule (#1106): never interpolate `${var.*}` into a local-exec `command`.**

```hcl
resource "null_resource" "install" {
  triggers = {
    cluster_name              = var.gke_cluster
    region                    = var.region
    project_id                = local.project.project_id
    resource_creator_identity = var.resource_creator_identity
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOF
      set -eo pipefail
      gcloud container clusters get-credentials "$GKE_CLUSTER" --region "$GKE_REGION" --project "$GCP_PROJECT_ID" \
        $${RESOURCE_CREATOR_IDENTITY:+"--impersonate-service-account=$RESOURCE_CREATOR_IDENTITY"}
    EOF
    # Values reach the script as environment variables, never as script text.
    environment = {
      GKE_CLUSTER               = var.gke_cluster
      GKE_REGION                = var.region
      GCP_PROJECT_ID            = local.project.project_id
      RESOURCE_CREATOR_IDENTITY = var.resource_creator_identity
    }
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOF
      set +e
      kubectl delete namespace demo --ignore-not-found || echo "Warning: cleanup failed"
    EOF
    environment = {
      GKE_CLUSTER = self.triggers.cluster_name   # destroy reads only self.triggers.*
    }
  }
}
```

- Use every value as a **quoted** shell variable (`"$GKE_CLUSTER"`).
- Destroy provisioners fill `environment` from `self.triggers.*`, so `triggers` must hold every value destroy needs.
- **Every user-settable variable that reaches a script needs an anchored `validation`** (`^...$`, for example `^[a-z]([-a-z0-9]{0,38}[a-z0-9])?$` for `gke_cluster`) **and a `tofu test` run** that passes shell metacharacters and lists the variable in `expect_failures`. Model: the `shell_metacharacters_rejected` run in `modules/Istio_GKE/tests/validate.tftest.hcl`.
- Create provisioners use `set -eo pipefail`; destroy provisioners use `set +e`, `--ignore-not-found` and `|| echo "Warning: ..."` so destroy never blocks.

Also:

- **Explicit `depends_on`** against the cluster and node pool, so Terraform does not attempt the install until Kubernetes is actually ready.
- **Waiting on a GCP-managed async feature must poll the actual status field, not object existence.** GKE Hub/Fleet features (Cloud Service Mesh, MCI, ACM) create their `membershipStates` entry in `PROVISIONING` state within seconds of a spec update — long before the managed control plane is actually live. A wait loop that treats entry existence as "ready" (e.g. `grep -c` on the raw `membershipStates` describe output) returns success prematurely, and a downstream `null_resource` that deploys workloads immediately after will create pods with no sidecar injected, since the injector webhook isn't there yet and Deployments don't retroactively pick one up. Poll `membershipStates['<membership-path>'].servicemesh.controlPlaneManagement.state` until it equals `ACTIVE` instead — see `Bank_GKE/asm.tf`'s `wait_for_service_mesh` for the canonical pattern, and size the timeout well above the ~20-25 minutes first-time control-plane provisioning can take in a fresh project.

## main.tf Boilerplate

Every module's `main.tf` starts with this scaffold. The exact shape varies (`AKS_GKE` uses an unconditional `random_id`, `Bank_GKE` makes it conditional), but the ingredients are identical:

```hcl
locals {
  random_id      = var.deployment_id != null ? var.deployment_id : random_id.default[0].hex
  project        = try(data.google_project.existing_project, null)
  project_number = try(local.project.number, null)

  default_apis     = [ /* module-specific list */ ]
  project_services = var.enable_services ? local.default_apis : []
}

resource "random_id" "default" {
  count       = var.deployment_id == null ? 1 : 0
  byte_length = 2
}

data "google_project" "existing_project" {
  project_id = trimspace(var.project_id)
}

resource "google_project_service" "enabled_services" {
  for_each                   = toset(local.project_services)
  project                    = local.project.project_id
  service                    = each.value
  disable_dependent_services = false   # do NOT flip to true — breaks other modules
  disable_on_destroy         = false   # do NOT flip to true — breaks other modules
}
```

`disable_dependent_services = false` and `disable_on_destroy = false` are critical. Multiple RAD Lab modules may be deployed into the same project; disabling APIs on destroy would break the others.

`disable_on_destroy = false` prevents Terraform from issuing a `serviceusage.services.disable` call when the resource record is destroyed. Without this, a `tofu destroy` on one module can silently disable an API (e.g. `container.googleapis.com`) that another module — or a manually deployed workload — still depends on. The resource record is removed from Terraform state but the API remains enabled in GCP — this is the correct behaviour.

`disable_dependent_services = false` prevents Terraform from cascade-disabling transitive API dependencies (e.g. disabling `container.googleapis.com` could otherwise automatically disable `containerregistry.googleapis.com`).

Modules that install workloads via `kubectl` also include a `null_resource.wait_for_container_api` that polls `gcloud services list` until `container.googleapis.com` reports as enabled before any cluster resource is created.

## outputs.tf Minimum

Every module exports at least `deployment_id` and `project_id`:

```hcl
output "deployment_id" {
  description = "Module Deployment ID"
  value       = var.deployment_id
}

output "project_id" {
  description = "Project ID"
  value       = local.project.project_id
}
```

Modules that expose user-facing endpoints (e.g. `Istio_GKE` with the Ingress Gateway IP) add more outputs with short `description` strings.

### Outputs per module

Standard outputs present in every GKE-based module (compare `modules/Istio_GKE/outputs.tf:17-38`):

- `deployment_id` — echoes the suffix (provided or generated) used in resource names.
- `project_id` — the GCP project where resources were deployed.
- `cluster_credentials_cmd` — a ready-to-paste `gcloud container clusters get-credentials ...` command for operators.
- `external_ip` (`Istio_GKE`) — reads `scripts/app/external_ip.txt` with a `fileexists()` fallback to `"IP not available"`. Nothing writes that file, so it always returns the fallback; don't copy it as a working pattern.

`VMware_Engine` exposes VMware-specific outputs instead of cluster credentials:

- `deployment_id`, `project_id` — same as GKE modules.
- `vmware_engine_network_id` — full resource ID of the VMware Engine Network.
- `private_cloud_id` — full resource ID of the GCVE private cloud.
- `vcenter_fqdn`, `nsx_fqdn`, `hcx_fqdn` — management console FQDNs accessible from the jump host.
- `network_peering_state` — current state of the VPC ↔ VMware Engine Network peering.
- `network_policy_id` — full resource ID of the network policy.

Attached-cluster modules (`AKS_GKE`, `EKS_GKE`) expose only `deployment_id` and `project_id` (`modules/AKS_GKE/outputs.tf:19,25`); there is no credentials output — they document the equivalent `gcloud container attached clusters get-credentials` command in their README.

## Documentation

Each module has one markdown file kept in sync with `variables.tf`, plus a shared lab guide under `docs/labs/`:

### README.md (~150–210 lines today)

Follow the exact table shape used by existing modules:

1. One-paragraph overview, including the `mig-{deployment_id}-*` resource naming convention.
2. Link out to the module's documentation with a two-level relative path — the deep dive at `docs/modules/<Module_Name>.md` (e.g. `[Bank_GKE.md](../../docs/modules/Bank_GKE.md)`) and/or the lab guide at `docs/labs/<Module_Name>.md` (e.g. `[Container_Migration.md](../../docs/labs/Container_Migration.md)`). **Never** link to a `LAB_GUIDE.md` inside the module directory — that file does not exist.
3. `## Usage` — a minimal `module "name" { source = "..." ... }` block.
4. `## Requirements` — provider versions table.
5. `## Providers` — same table, lightly different.
6. `## Modules` (optional) — nested submodules.
7. `## Resources` — short table of `name | type`.
8. `## Inputs` — full `name | description | type | default | required` table for every variable in `variables.tf`.
9. `## Outputs` — matching table.

The README's Inputs table must reflect defaults and descriptions from `variables.tf` verbatim (minus the `{{UIMeta ...}}` tag). When updating a variable, update the README in the same change.

### Deep dive — `docs/modules/<Module_Name>.md`

A technical walkthrough (≈220–380 lines today): architecture, the resources created, networking, security model and operational guidance. `docs/modules/Istio_GKE.md` is the reference example. It is published to docs.radmodules.dev and carries no YAML front matter.

### Lab guide — `docs/labs/<Module_Name>.md`

Long-form hands-on lab guide shared across the repo. Lives at `docs/labs/<Module_Name>.md` (e.g. `docs/labs/Container_Migration.md`). Covers: Overview & Architecture → Lab Setup → numbered Exercises → Cleanup → Reference. The `module_documentation` variable default in `variables.tf` must point at published documentation for the module, **not** at a `LAB_GUIDE.md` inside the module. Two forms are in use today: the docs site (`https://docs.radmodules.dev/docs/modules/<Module_Name>` — `AKS_GKE`, `Bank_GKE`, `EKS_GKE`, `Istio_GKE`, `MC_Bank_GKE`) and the raw GitHub lab-guide URL (`https://github.com/techequitycloud/rad-modules/blob/main/docs/labs/<Module_Name>.md` — `Container_Migration`, `Gemini_Enterprise`, `Migration_Center`, `VMware_Engine`). Match whichever form the module you copied from uses.

> **Do not create `LAB_GUIDE.md` inside a module directory.** The lab guide is always at `docs/labs/<Module_Name>.md`.

## Other invariants

- **No `prevent_destroy` in the modules today**: the only `lifecycle { prevent_destroy = … }` block anywhere under `modules/` is on `VMware_Engine`'s `google_project_iam_member.vmmigration_sa_user`, and it is set to `false` (`modules/VMware_Engine/main.tf:68`) so a full `tofu destroy` is never blocked. If you ever need an IAM binding to outlive a destroy, flipping that flag is the mechanism — but confirm the platform destroy pipeline can still complete first.
- **`project_id` variable name**: All modules use `project_id` (not `existing_project_id` or any other alias) for the GCP project input.
- **Region variable name**: All modules use `region` (not `gcp_region`) for the GCP region input. The `AKS_GKE` module additionally exposes `gcp_location` (the GKE Hub registration region) and `azure_region`; `EKS_GKE` exposes `gcp_location` and `aws_region`.
- **MC_Bank_GKE ConfigMaps**: ConfigMaps and Services are applied to every cluster in the fleet. Only database StatefulSets are restricted to the primary cluster. Applying ConfigMaps to all clusters ensures non-primary application pods can resolve backend service addresses via MCS.

## Running a module

### Local (OpenTofu/Terraform)

```bash
cd modules/Istio_GKE
tofu init
tofu plan  -var="project_id=my-gcp-project"
tofu apply -var="project_id=my-gcp-project"
tofu destroy -var="project_id=my-gcp-project"
```

Before running any of the above against an unfamiliar/managed project (e.g. a Qwiklabs
lab): (1) if using an isolated `CLOUDSDK_CONFIG=<dir>` for this identity, also export
`GOOGLE_APPLICATION_CREDENTIALS="<dir>/application_default_credentials.json"` — `tofu`
does not honor `CLOUDSDK_CONFIG` itself (`docs/dev/troubleshooting.md`, "`PERMISSION_DENIED` on a project you can
definitely access"); (2) check `gcloud org-policies describe
constraints/gcp.resourceLocations --project=<id> --effective` before assuming the
module's default `region` is deployable there (`docs/dev/troubleshooting.md`, "Regional resource creation fails
with `violates constraint constraints/gcp.resourceLocations`").

### Via the RAD Modules Launcher

```bash
cd rad-launcher
python3 installer_prereq.py
python3 radlab.py
```

`radlab.py` interactively prompts for a module, project, and variables, then drives `tofu init/apply` under the hood.

### Via the RAD UI platform

The platform invokes Cloud Build with the YAML files in `rad-ui/automation/`:

- `cloudbuild_deployment_create.yaml` — `tofu apply`; **timeout: 3600s**
- `cloudbuild_deployment_update.yaml` — re-apply with changed variables; **timeout: 3600s**
- `cloudbuild_deployment_destroy.yaml` — `tofu destroy`; **timeout: 3600s**
- `cloudbuild_deployment_purge.yaml` — no `tofu` run: reports the deployment folder's size and file count, **retains** the Terraform state and deployment files, and writes a purge audit record (actual GCS deletion happens later, in `rad-automation`'s `deployment_cleanup`, after a soft-delete grace period — see `docs/dev/pipelines.md`); **timeout: 600s**

**No provider cache**: #1093 removed the GCS provider cache; every `tofu init` downloads providers.

**Preflight and retry** (create/update): `scripts/preflight_target_project.sh` checks the target project, billing and `serviceusage.services.enable` before the plan and prints `RAD_PREFLIGHT_*` lines the webapp matches on; an apply is retried once only when every error matches `scripts/apply_retry_policy.sh`. Details and the rules for changing either are in `docs/dev/pipelines.md`.

**Kubernetes rollout timeout handling**: When `tofu apply` exits non-zero because a `kubectl rollout status` wait timed out (matched by patterns like `timed out waiting for the condition`, `Deployment.*timed out`, `StatefulSet.*timed out`), both the create and update pipelines treat this as a **partial success** rather than a failure. The infrastructure and Kubernetes objects are fully provisioned; pods continue their own health checks independently. This prevents spurious deployment failures caused by slow image pulls or node scheduling delays. For the main infrastructure apply (`apply_infrastructure.sh` / `apply_infrastructure_update.sh`) the tolerance is narrow: `rollout_timeout_policy.sh` accepts the failure **only** when the apply printed at least one `Error:` block and **every** block is a workload rollout timeout — any other error, or no error block at all (OOM, a killed process), still fails the build — and a tolerated timeout is recorded as the `rolloutTimeoutTolerated` build-step output so a "pods still starting" SUCCESS is distinguishable afterwards. The separate Kubernetes apply phase still inlined in the create and update YAML uses the older broad pattern match over its own output.

**The heavy step logic no longer lives in the YAML.** Cloud Build rejects an entire build config — before it runs, with no step output to read — when any single step arg exceeds 10,000 characters. The heaviest steps have been extracted to `rad-ui/automation/scripts/` and are staged onto a shared `pipeline-scripts` volume, then sourced from `/pipeline/`:

`ls rad-ui/automation/scripts/` is the current list (apply, prepare-destroy, plan-cycle, concurrent-build guard, preflight, retry and rollout-timeout policies, state redaction), each with a `*_test.sh` where one exists. Run `bash scripts/ci-local.sh --only cloudbuild-args --only pipeline-scripts` after editing any of them or any pipeline YAML. `check_step_arg_limits.py` enforces the 10,000-character cap (warning above 9,000), Cloud Build's rule that a named `volumes:` entry is referenced by two or more steps, and a ban on printing the contents of `terraform.tfvars.json` (`jq keys` is fine). The operational detail (self-heal scope, the concurrent-build guard, `DESTROY_MAX_ATTEMPTS`, secret handling) is in `docs/dev/pipelines.md`.

These pipelines are invoked by the platform, not by module developers directly.

## CSM revision label and providers in use

### CSM revision label ↔ GKE release channel (Bank_GKE, MC_Bank_GKE)

| `release_channel` | `istio.io/rev` label | 
|---|---|
| `REGULAR` (default) | `asm-managed` |
| `RAPID` | `asm-managed-rapid` |
| `STABLE` | `asm-managed-stable` |

Always derive this from `local.asm_revision`, never hardcode `asm-managed` — see the CSM entries in `docs/dev/troubleshooting.md` for the failure mode.

### Common providers

The table shows which providers each module actively uses. GKE-based modules, `VMware_Engine`, `Container_Migration`, and `Migration_Center` also configure a `google-beta` provider block in `provider-auth.tf` as a convenience (for future use), but no resources are currently assigned to it. `Gemini_Enterprise` also configures one and does use it (`google_project_service_identity.discoveryengine`).

| Module | google | kubernetes | kubectl | helm | azurerm | aws | tls | random | null | external | time / http |
|---|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|
| Istio_GKE | ✓ | ✓ | | | | | | ✓ | ✓ | | |
| Bank_GKE | ✓ | ✓ | ✓ | | | | | ✓ | ✓ | | ✓ |
| MC_Bank_GKE | ✓ | ✓ (×N aliases) | | | | | | ✓ | ✓ | | |
| AKS_GKE | ✓ | | | ✓ | ✓ | | | ✓ | | | |
| EKS_GKE | ✓ | | | ✓ | | ✓ | | ✓ | | | |
| VMware_Engine | ✓ | | | | | | | ✓ | ✓ | ✓ | |
| Container_Migration | ✓ | | | | | | | ✓ | ✓ | | |
| Migration_Center | ✓ | | | | | ✓ | ✓ | ✓ | ✓ | | |
| Gemini_Enterprise | ✓ | | | | | | | ✓ | ✓ | | |

## Checklist When Adding a New Module

1. Copy an existing module of similar shape (`AKS_GKE` for attached, `Istio_GKE` or `Bank_GKE` for native GKE).
2. Rename the directory to `PascalCase_WithUnderscores`.
3. Replace all Apache 2.0 copyright years where appropriate, but keep "Google LLC".
4. Update `module_description`, `module_dependency`, `module_services`, `credit_cost` defaults in `variables.tf` to match the new scope.
5. Keep the ten standard variables intact. Add module-specific variables in their own `SECTION N`, each with a `{{UIMeta group=N order=NNN }}` tag.
6. Update `default_apis` in `main.tf` to the APIs actually required.
7. Decide Pattern A vs Pattern B for provider auth; delete the unused file.
8. Rewrite `README.md` tables against the final `variables.tf`, and write the lab guide at `docs/labs/<Module_Name>.md`. Update `module_documentation` default in `variables.tf` to point to its GitHub URL.
9. Run `tofu fmt -recursive` and `tofu validate` in the module directory before committing.
10. Smoke test via `rad-launcher` with a minimal `--varfile` before declaring done.
11. Give every `required_providers` entry an upper bound (`~> N.0`, not a bare `>= N.0.0`). `.terraform.lock.hcl` is gitignored repo-wide, so an unbounded constraint lets a fresh `tofu init` silently resolve a new major version and break the module before it reaches the cloud provider — confirmed live when `AKS_GKE`'s unbounded `azurerm` constraint resolved 5.0.1 and failed on a newly-required `node_provisioning_profile` block.
12. For every user-settable variable that reaches a `local-exec` script: pass it through `environment` (never `${var.*}` in `command`), give it an anchored `validation`, and add a `tofu test` run proving shell metacharacters are rejected (see "Post-Provisioning Scripts").
