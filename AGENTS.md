# AGENTS.md

This file is a pointer for tools that read `AGENTS.md`. It holds no rules of its own.

- **Read `CLAUDE.md` first.** It is the single source of truth for this repo; if anything here or elsewhere conflicts with it, `CLAUDE.md` wins.
- Module implementation guide: `SKILLS.md`. Binding module conventions: `.agent/skills/module-conventions/SKILL.md`.
- Skill folders: `.agent/skills/` (Antigravity format: `repository-context`, `gke-application-modules`, `attached-cluster-modules`, `module-conventions`, and generic Google Cloud skills).
- Task workflows: `.claude/commands/` (`add-module`, `audit-module`, `check-conventions`, `security-scan`, `add-docs`, `sync-docs`, `deploy-test`). Troubleshooting: `docs/dev/troubleshooting.md`.
