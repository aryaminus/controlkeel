# Capability Matrix

What each surface must, may and must not offer. `test/controlkeel/capability_matrix_test.exs`
compares this table with the real CLI commands, MCP tools and routes, and fails when they
disagree or when something new is not listed there.

- `required`: the surface offers it
- `optional`: the surface may offer it, and some do not today
- `forbidden`: the surface must not offer it

The API column covers every HTTP endpoint made for programs, not only `/api/v1`. The web
column covers pages. A page can have controls that the route list does not show.

| Capability | CLI | Local MCP | Hosted MCP | API | Web | Reason |
| --- | --- | --- | --- | --- | --- | --- |
| Setup and attach | required | required | forbidden | optional | optional | Writes files on your computer, so a remote agent cannot do it. The API part works in local mode only. |
| Program and server | required | optional | forbidden | forbidden | forbidden | Starts, updates and checks the installed program. |
| Sign-in | required | forbidden | forbidden | required | required | Proves who a person is. An agent uses a service account. |
| Context | required | required | required | required | optional | An agent must be able to recover the state of its work on any surface. |
| Validation | required | required | required | required | optional | The check must be reachable from wherever the work happens. |
| Findings | required | required | required | required | required | Agents record findings and people read them. |
| Clearing findings | required | optional | forbidden | required | required | A person decides. The API refuses service accounts that approve or reject, and the local tool asks the person. |
| Review requests | required | required | required | required | required | Agents ask for a review and read the answer. |
| Review approval | required | optional | forbidden | required | required | A person decides. The API refuses service accounts. The local tool records the answer of the person at the computer. |
| Sessions | required | required | optional | required | required | Every record belongs to a session. |
| Tasks | required | required | optional | required | required | A task carries the findings and proofs. |
| Running and routing agents | required | required | required | required | forbidden | Work for agents and scripts, not for a browser. |
| Proofs | required | required | required | required | required | Everyone must be able to check the evidence. Completing a task creates a proof, and no MCP tool creates one directly. |
| Benchmark results | required | required | required | required | required | Shows whether a change made things better or worse. |
| Running benchmarks | required | forbidden | forbidden | required | optional | A run costs time and money, so a person or CI starts it. |
| Observability reports | required | required | required | required | required | Scripts, agents and people need the same numbers. |
| Changing the learning loop | required | forbidden | forbidden | forbidden | optional | A person approves what becomes a test. |
| Audit log and history | required | optional | optional | required | required | Auditors need an export they can keep. |
| Release and deployment | required | optional | forbidden | required | required | The release check is shared. The MCP tool reads and writes project files, so it stays local. |
| Memory | required | required | required | required | optional | Agents write and search it. |
| Budget and spend | required | required | required | required | optional | Agents check what is left before they spend. |
| Budget caps | required | forbidden | forbidden | forbidden | required | The spender must not set the limit. This means an organization's cap; a session gets its own budget when it is created, and a service account can't set it above the workspace's. |
| Membership and roles | required | forbidden | forbidden | forbidden | required | Decides who has access. |
| Organizations and workspaces | required | forbidden | forbidden | forbidden | required | Creates the boundary that access checks rely on. |
| Policy sets | required | forbidden | forbidden | optional | required | An agent must not write its own rules over MCP. The API needs `policy_sets:write`. |
| Service accounts | required | forbidden | forbidden | optional | required | An agent must not create credentials over MCP. The API needs `service_accounts:write`, and an account can only grant scopes it holds. |
| Workspace tool policy | required | forbidden | forbidden | optional | required | Limits which tools agents may use. |
| Webhooks | required | forbidden | forbidden | optional | required | Sends data to an outside address. |
| Model providers | required | forbidden | forbidden | optional | optional | Holds keys. The API part works in local mode only. |
| Skills and plugins | required | required | required | optional | optional | Agents load skills. Installing them writes files, so it stays local. |
| Files, git and code | optional | required | forbidden | forbidden | forbidden | Acts on the checkout on your computer. |
| Outcomes and regressions | required | required | required | optional | optional | Agents report what happened. |
| Outside services | forbidden | optional | forbidden | forbidden | forbidden | A local record of calls an agent makes to other services. |
| GitHub repositories | required | forbidden | forbidden | optional | required | Links a repository to a workspace. |
| Cloud sync | required | forbidden | forbidden | required | forbidden | Servers talk to each other with workspace keys. |
| Self-hosting | required | forbidden | forbidden | forbidden | forbidden | For the person who runs the server. |
| Model proxy | forbidden | forbidden | forbidden | required | forbidden | Model clients call it directly. |
| Protocol endpoints | forbidden | forbidden | forbidden | required | forbidden | Carries hosted MCP and A2A. |
| Personal data | forbidden | forbidden | forbidden | forbidden | required | Each person exports or erases their own data. |
| Public pages and old links | forbidden | forbidden | forbidden | forbidden | required | Documentation, and redirects from old addresses. |

## People only

Agents cannot do these over hosted MCP or A2A, and no OAuth scope for those protocols allows them:

- Review approval
- Budget caps
- Membership and roles
- Organizations and workspaces
- Policy sets
- Service accounts

Locally, `ck_review_feedback` can record a review decision. Over `/api/v1`, a service account
can manage policy sets and service accounts when it holds the matching scope.

## Changing it

When you add a command, tool or route, list it in the test under its capability. If a cell
changes, change this table and say why in the last column.
