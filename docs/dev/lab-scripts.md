# Standalone Istio lab scripts (`scripts/gcp-istio-*`)

Internal reference (not published). Moved from the root `SKILLS.md` §10; section numbers below are kept so old references still resolve.

The scripts under `scripts/gcp-istio-traffic/` and `scripts/gcp-istio-security/`
are self-contained bash demos of Istio, independent of `modules/Istio_GKE` —
neither is invoked by the Terraform module and neither shares its lifecycle.
They exist to teach Istio concepts interactively (menu-driven, step-numbered)
rather than to operate a specific deployment. This section documents the
conventions both scripts share, and the mistakes that are easy to make when
extending them.

## 10.1 The menu/`.env`/`MODE` mechanism

Both scripts share one structure:

- A `while :` loop prints a numbered menu and reads a **full line** (plain
  `read`, not `read -n 1`) into `$REPLY`, then dispatches on
  `case "${REPLY^^}" in`. Because it reads a full line, multi-character
  replies work — this is what makes the lettered sub-step pattern in §10.2
  possible without any input-handling changes.
- Option `0` selects one of three modes, stored in `$MODE` for the rest of
  the process: `1` = preview (echo commands, run nothing), `2` = create
  (actually run them), `3` = delete (tear down). Every other step's `case`
  block branches on `$MODE`, and in preview mode the echoed command must
  match the real one printed in create mode — verify this by hand when
  editing a step; it is the most common place for drift (e.g. an escaped
  `\$VAR` in the preview echo not matching an unescaped `$VAR` in the
  real command it's supposed to preview).
- Persistent configuration lives in `./<script-dir>/.env`, sourced with
  `source $PROJDIR/.env` at the top of every step and re-exported as shell
  vars. **`.env` is not append-only** — it gets fully rewritten via
  `cat <<EOF > $PROJDIR/.env` at several points (the initial bootstrap
  before the menu loop starts, and inside option `0`'s create/delete
  branches, once per script). **Any new variable you want to persist across
  a restart or a re-run of option `0` must be added to every one of those
  heredocs**, not just wherever it's first set — otherwise the next time a
  user runs option `0` (a normal, expected action per each script's own
  README: "run option 0 again ... to switch projects later"), the rewrite
  silently drops the variable back to unset. `ISTIO_MODE` (§10.3) is a
  concrete example: it's set by step `4A`/`4B`, but also has to appear in
  all three `.env`-rewrite heredocs, each pinned to `${ISTIO_MODE:-sidecar}`
  so a rewrite preserves whatever the current shell value is instead of
  discarding it.
- A `STEP` string accumulates every step executed this session (e.g.
  `,0,1,4A,5`) and is printed in the menu header purely for the user's own
  orientation — it is not read by the script itself.

## 10.2 Adding a mode choice: lettered sub-steps, not new step numbers

When `gcp-istio-security.sh` and `gcp-istio-traffic.sh` needed a
sidecar-vs-ambient choice at install time, the install step became `4A`
(sidecar) / `4B` (ambient) instead of either renumbering every later step or
re-asking the choice at each one. The pattern, if you need it again:

1. Split the single step into lettered variants covering only the command
   that actually differs (the `istioctl install` invocation).
2. Have each variant persist its choice to `.env` as its own variable
   (`ISTIO_MODE`), following the rewrite rule in §10.1.
3. Every *later* step reads that variable and branches **internally** where
   its behavior genuinely differs — it does not get its own lettered
   variant unless its command, not just a parameter, diverges. Step `5`
   (namespace configuration) is a single step with an `if`/`else` on
   `$ISTIO_MODE`, not `5A`/`5B`.
4. Only add a new step when the divergent behavior doesn't fit as a branch
   in an existing one — `gcp-istio-security.sh`'s step `9` (ambient L7
   policy attachment, §10.5) is a full new step because it demonstrates a
   contrast, not a mode-conditional variant of existing content.

## 10.3 Gotcha: steps that reset the namespace must respect the active mode

Some steps intentionally delete and recreate the application namespace at
their end, to hand the next step a clean slate (`gcp-istio-security.sh`
steps `6` and `8` both do this). Before ambient mode existed, that reset
could safely hardcode `kubectl label namespace ... istio-injection=enabled`
— there was only one mode. Once a step earlier in the flow (`4B`/`5`) can
put the namespace in ambient mode, a reset that still hardcodes sidecar
labeling **silently reverts ambient mode** the moment the user runs the next
step, with no error — the namespace still exists, it's just wrong, and
nothing downstream fails loudly. The fix is the same `if [ "$ISTIO_MODE" ==
"ambient" ]` branch used in step `5`, reapplying the
`istio.io/dataplane-mode=ambient` label **and** redeploying the waypoint
(`istioctl waypoint apply`) — the recreate also destroyed the waypoint,
since it's a namespaced resource. When adding any new "clean slate" reset to
either script, check whether it re-establishes mode state, not just the
workloads.

## 10.4 Gateway API vs legacy Istio API: what each one can and can't express

Both scripts now use the Kubernetes Gateway API (`gateway.networking.k8s.io`
`Gateway`/`HTTPRoute`) for ingress and for traffic mirroring, and keep the
legacy `networking.istio.io` API (`VirtualService`/`DestinationRule`) for
everything else. This isn't a stylistic choice — Gateway API genuinely
cannot express some of what these demos need:

| Feature | Gateway API | Legacy Istio API |
|---|---|---|
| Ingress routing (host/path → Service) | `Gateway` + `HTTPRoute`; the `Gateway` resource auto-provisions its own proxy Deployment/Service | `Gateway` + `VirtualService` (proxy must be provisioned separately) |
| Traffic mirroring | `HTTPRoute` `RequestMirror` filter, including `percent` — native, and can attach directly to a `Service` via `parentRefs` for east-west routing with no `Gateway`/waypoint involved | `VirtualService.mirror`/`mirrorPercentage` |
| Weighted/version-based (subset) routing | `backendRefs` point at distinct **Services**, not label-selected subsets of one Service — there is no Gateway API equivalent of `DestinationRule.subsets` | `VirtualService` + `DestinationRule.subsets` |
| Fault injection (delay/abort) | **Not supported.** No core filter exists, and upstream declined to add one (istio/istio#54196) | `VirtualService.http[].fault` |
| Circuit breaking / connection pool / outlier detection | Not supported | `DestinationRule.trafficPolicy` |
| Egress TLS to external services | Not supported | `DestinationRule.trafficPolicy.tls` + `ServiceEntry` |

Consequence for anyone converting a VirtualService-based mirroring or
subset-routing example to Gateway API: if the resource being mirrored/routed
is defined as one Service with version labels (the `DestinationRule.subsets`
pattern), it has to be split into one real Service per version first —
`backendRefs` cannot select by label. `gcp-istio-security.sh`'s mirroring
step does exactly this (added `httpbin-v1`/`httpbin-v2` Services alongside
the pre-existing shared `httpbin` Service).

## 10.5 Ambient mode: L7 needs a waypoint, and `AuthorizationPolicy` needs `targetRefs`

Ambient mode's per-node `ztunnel` proxy is **L4-only** — mTLS, L4
authorization (principal/namespace/port), and telemetry. Any L7 feature
(HTTP routing, header matching, fault injection, `RequestAuthentication`,
method/path-scoped `AuthorizationPolicy` rules) is only enforced once a
**waypoint proxy** exists for the destination — deploy one with
`istioctl waypoint apply --namespace <ns>` (§10.1's mode-choice step does
this once, up front, so every later L7 feature in both scripts keeps
working without further changes). A waypoint is itself a Gateway API
`Gateway` object (`gatewayClassName: istio-waypoint`) — `kubectl get gateway`
in the namespace will show it.

The one landmine a waypoint alone does **not** fix: `AuthorizationPolicy`
resources that select their target workload with `selector` (the idiom used
throughout `gcp-istio-security.sh`'s step `8`) rather than `targetRefs`
pointing at a `Service`/`Gateway`. Under ambient, an L7 rule attached with
`selector` **fails closed** — ztunnel can't evaluate it, so it's treated as
a deny-everything policy, not skipped or left permissive. This is silent:
nothing in `kubectl get authorizationpolicy` flags it as broken. Step `8`'s
examples are deliberately left as `selector`-based (they're correct for
their own always-sidecar `foo`/`bar`/`legacy` namespaces); step `9` exists
specifically to demonstrate the `selector` failure and the `targetRefs` fix
side by side, rather than silently rewriting step `8`.

## 10.6 Keep standalone scripts consistent with the Terraform module

When either script needs an `istioctl install`/`waypoint`/label command for
ambient or sidecar mode, copy it from `modules/Istio_GKE/istioambient.tf` /
`istiosidecar.tf` rather than inventing new flags — those files are the
canonical, already-tested source for these commands. Note one deliberate
divergence: the Terraform module's ambient install explicitly enables a
`components.ingressGateways[0]` component (a classic Istio-managed ingress
deployment), because the module doesn't use Gateway API for ingress. The
standalone scripts do use Gateway API for ingress (§10.4), so they omit that
component — the `Gateway` resource created in a later step provisions its
own proxy. Don't "fix" this by adding it back for consistency; it would
leave two competing ingress proxies.

## 10.7 `ISTIO_VERSION` is tracked in three places, independently

`modules/Istio_GKE/variables.tf`'s `istio_version` default,
`scripts/gcp-istio-traffic/gcp-istio-traffic.sh`'s hardcoded
`ISTIO_VERSION=...` in its `.env` bootstrap, and the equivalent line in
`scripts/gcp-istio-security/gcp-istio-security.sh` are three independent
defaults with no shared source of truth. Bumping one does not bump the
others — this repo has already shipped that drift once (the module moved to
a current release while both scripts stayed on an EOL version until a
follow-up commit synced them). When updating the default Istio version
repo-wide, grep for `ISTIO_VERSION=` and `istio_version` and update every
hit, including the two `docs/` files that quote the version in prose.
