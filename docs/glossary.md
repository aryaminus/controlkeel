# ControlKeel Glossary

Normative entity vocabulary across the web UI, `/api/v1`, MCP, CLI, and docs.

## Core hierarchy

```
Org ──< Workspace ──< Session ──< Task ──< {Finding, Review, ProofBundle, Invocation, SessionEvent}
                 └──< MemoryRecord, ServiceAccount, Webhook, BenchmarkSuite
```

## Terms

- **Org (`orgs`)**: Top-level tenant boundary. Owns memberships, policy sets, billing/budgets, and workspaces. In local mode, a single `default-organization` is provisioned automatically.
- **Workspace (`workspaces`)**: Scoped project/repository container inside an org. Owns sessions, memory records, service accounts, webhooks, tool policies, and benchmarks.
- **Session (`sessions`)**: A governed run of work inside a workspace (previously called a *mission* in early code/docs; **Session** is the canonical term). Tracks risk tier, budget, tasks, reviews, findings, and proof bundles.
- **Task (`tasks`)**: A discrete unit of work inside a session with status, checks, and proof bundle generation.
- **Finding (`findings`)**: A recorded security, policy, or quality issue discovered during validation or review. Blocking findings gate task completion and release readiness.
- **Review (`reviews`)**: A human-in-the-loop approval packet submitted by an agent (`ck_review_submit`) and decided by a human reviewer.
- **ProofBundle (`proof_bundles`)**: Durable, verifiable evidence snapshot of completed work, checks, and decisions for a task/session.
- **Project Root (`controlkeel/project.json`)**: A local filesystem directory bound to a workspace and session (never a tenant entity; distinct from a **Workspace**).
