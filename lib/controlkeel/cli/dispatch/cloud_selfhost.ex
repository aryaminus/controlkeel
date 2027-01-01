defmodule ControlKeel.CLI.Dispatch.CloudSelfhost do
  @moduledoc false

  alias ControlKeel.Mission
  alias ControlKeel.Accounts
  alias ControlKeel.CLI.Output
  alias ControlKeel.Platform
  alias ControlKeel.Repo
  alias ControlKeel.Mcp.ProtocolAccess
  import ControlKeel.CLI, except: [run_command: 2]

  def run_command(%{command: :cloud_doctor, options: options}, _project_root) do
    report = ControlKeel.Cloud.Doctor.report()
    lines = ControlKeel.Cloud.Doctor.format(report)

    if report.ok do
      reply(options, report, lines)
    else
      reply_error(options, Enum.join(lines, "\n"), report)
    end
  end

  def run_command(%{command: :cloud_connect, options: options}, _project_root) do
    force? = options[:rotate] || false
    enroll_url = options[:enroll]
    name = options[:name]
    invite = options[:invite]

    case ControlKeel.Cloud.Workspace.Identity.ensure(force: force?) do
      {:ok, identity, outcome} ->
        action =
          case outcome do
            :existing -> "Already connected"
            :created -> "Workspace identity created"
            :rotated -> "Workspace identity rotated"
          end

        base = [
          action,
          "Workspace ID: #{identity.workspace_id}",
          "Algorithm: #{identity.algorithm}",
          "Fingerprint: #{ControlKeel.Cloud.Workspace.Identity.short_fingerprint(identity)}...",
          "Created at: #{DateTime.to_iso8601(identity.created_at)}",
          "Identity path: #{identity.path}"
        ]

        payload = %{
          "outcome" => outcome,
          "workspace_id" => identity.workspace_id,
          "algorithm" => identity.algorithm,
          "fingerprint" => ControlKeel.Cloud.Workspace.Identity.short_fingerprint(identity),
          "created_at" => identity.created_at,
          "path" => identity.path,
          "enrolled_with" => enroll_url
        }

        case enroll_url do
          nil ->
            reply(
              options,
              payload,
              base ++
                [
                  "Note: this is a local identity primitive. Pass --enroll <url> to register with a control plane."
                ]
            )

          url when is_binary(url) and url != "" ->
            case enroll_remote(identity, url, name: name, invite_token: invite) do
              {:ok, summary_lines} -> reply(options, payload, base ++ summary_lines)
              {:error, reason} -> {:error, "Enrolment failed: #{reason}"}
            end
        end

      {:error, reason} ->
        {:error, "Failed to generate workspace identity: #{inspect(reason)}"}
    end
  end

  def run_command(%{command: :audit_export, options: options}, _project_root) do
    alias ControlKeel.Cloud.Audit.Export
    alias ControlKeel.Cloud.ComplianceTemplate

    json? = Output.json_option?(options)

    with {:ok, scope_opts} <- resolve_audit_scope(options),
         {:ok, since_opt} <- parse_optional_datetime(options[:since], "since"),
         {:ok, until_opt} <- parse_optional_datetime(options[:until], "until"),
         build_opts <-
           scope_opts
           |> maybe_append(:since, since_opt)
           |> maybe_append(:until, until_opt),
         {:ok, bundle} <- Export.build(build_opts),
         {:ok, export_payload} <- maybe_render_compliance_template(bundle, options[:template]),
         {:ok, final_payload} <- maybe_sign_audit_export(export_payload, options) do
      json = Jason.encode!(final_payload, pretty: true)

      case options[:out] do
        nil ->
          {:ok, [json]}

        path ->
          case File.write(path, json) do
            :ok when json? ->
              # The export itself is printed bare, so this command adds its own envelope.
              payload = %{
                "path" => path,
                "scope" => bundle["scope"],
                "template" => options[:template] || "raw",
                "findings" => length(bundle["findings"]),
                "reviews" => length(bundle["reviews"]),
                "mcp_calls" => length(bundle["mcp_tool_calls"])
              }

              {:ok, [Output.success_json("audit export", payload, version: version())]}

            :ok ->
              {:ok,
               [
                 "Audit export written",
                 "Path: #{path}",
                 "Scope: #{bundle["scope"]["type"]}/#{bundle["scope"]["id"]}",
                 "Template: #{options[:template] || "raw"}",
                 "Findings: #{length(bundle["findings"])}",
                 "Reviews: #{length(bundle["reviews"])}",
                 "MCP calls: #{length(bundle["mcp_tool_calls"])}"
               ]}

            {:error, reason} ->
              {:error, "Failed to write #{path}: #{inspect(reason)}"}
          end
      end
    else
      {:error, :scope_required} ->
        {:error, "Provide --workspace <slug> or --org <slug>"}

      {:error, :scope_conflict} ->
        {:error, "Pass exactly one of --workspace or --org"}

      {:error, :unknown_workspace} ->
        {:error, "Workspace not found"}

      {:error, :unknown_org} ->
        {:error, "Org not found"}

      {:error, {:invalid_datetime, name}} ->
        {:error, "--#{name} must be an ISO8601 timestamp (e.g. 2026-01-01T00:00:00Z)"}

      {:error, :unsupported_template} ->
        {:error,
         "--template must be one of: " <>
           Enum.join(ComplianceTemplate.supported_templates(), ", ")}

      {:error, :missing_signing_key_env} ->
        {:error, "--sign requires --signing-key-env <ENV>"}

      {:error, {:missing_signing_key, env}} ->
        {:error, "Signing key environment variable is not set: #{env}"}

      {:error, reason} ->
        {:error, "Failed: #{inspect(reason)}"}
    end
  end

  def run_command(%{command: :user_create, options: options}, _project_root) do
    alias ControlKeel.Accounts

    with {:ok, email} <- require_string_option(options[:email], "email") do
      attrs = %{email: email, name: options[:name]}

      case Accounts.create_user(attrs) do
        {:ok, user} ->
          reply(options, %{"id" => user.id, "email" => user.email, "name" => user.name}, [
            "User created",
            "ID: #{user.id}",
            "Email: #{user.email}",
            "Name: #{user.name || "(none)"}"
          ])

        {:error, changeset} ->
          {:error, "Failed to create user: #{format_changeset_errors(changeset)}"}
      end
    else
      {:error, {:missing_option, opt}} -> {:error, "Missing required option --#{opt}"}
    end
  end

  # TODO(ck-cli-auth): org_create calls Accounts.create_org/1 which inserts a
  # bare org row with NO owner membership. This is intentional for now because
  # the CLI has no concept of a "current user" — there is no login/identity
  # primitive, stored credential, or session token tying the CLI to a User row.
  #
  # Consequence: CLI-created orgs are orphaned from a membership perspective.
  # After cloud migration, Accounts.list_orgs_for_user/1 will not return them,
  # and Accounts.authorize_cloud_execution/2 will reject cloud runtime work on
  # their workspaces (no membership → {:error, :unauthorized}).
  #
  # Fix: once CLI auth is introduced (e.g. `controlkeel login` storing a user
  # identity, or a --user-id/--email flag resolved to a User), this handler
  # must call Accounts.create_org_with_owner/2 instead of create_org/1 so an
  # active owner membership is created atomically with the org.
  def run_command(%{command: :org_create, options: options}, _project_root) do
    alias ControlKeel.Accounts
    alias ControlKeel.Mission

    with {:ok, name} <- require_string_option(options[:name], "name"),
         {:ok, slug} <- require_string_option(options[:slug], "slug") do
      case Accounts.create_org(%{name: name, slug: slug}) do
        {:ok, org} ->
          base_lines = [
            "Org created",
            "ID: #{org.id}",
            "Name: #{org.name}",
            "Slug: #{org.slug}",
            "Status: #{org.status}"
          ]

          payload = Map.take(org, [:id, :name, :slug, :status])

          case maybe_create_default_workspace(org, options) do
            {:ok, workspace} ->
              reply(
                options,
                Map.put(
                  payload,
                  :default_workspace,
                  Map.take(workspace, [:id, :name, :slug, :status])
                ),
                base_lines ++ ["Default workspace: #{workspace.name} (#{workspace.slug})"]
              )

            {:error, changeset} ->
              warning =
                "failed to create default workspace: #{format_changeset_errors(changeset)}"

              reply(
                options,
                Map.put(payload, :warning, warning),
                base_lines ++ ["Warning: #{warning}"]
              )

            :skip ->
              reply(options, payload, base_lines)
          end

        {:error, changeset} ->
          {:error, "Failed to create org: #{format_changeset_errors(changeset)}"}
      end
    else
      {:error, {:missing_option, opt}} -> {:error, "Missing required option --#{opt}"}
    end
  end

  def run_command(%{command: :workspace_create, options: options}, _project_root) do
    alias ControlKeel.Mission

    org_slug = options[:org]

    with {:ok, org_slug} <- require_string_option(org_slug, "org"),
         {:ok, name} <- require_string_option(options[:name], "name"),
         org when not is_nil(org) <- Accounts.get_org_by_slug(org_slug) do
      slug = options[:slug]

      case Mission.create_workspace(%{
             name: name,
             slug: slug,
             industry: "general",
             agent: "claude",
             budget_cents: 0,
             compliance_profile: "general",
             status: "active",
             org_id: org.id
           }) do
        {:ok, workspace} ->
          payload =
            workspace |> Map.take([:id, :name, :slug, :status]) |> Map.put(:org, org.slug)

          reply(options, payload, [
            "Workspace created",
            "ID: #{workspace.id}",
            "Org: #{org.slug}",
            "Name: #{workspace.name}",
            "Slug: #{workspace.slug}",
            "Status: #{workspace.status}"
          ])

        {:error, changeset} ->
          {:error, "Failed to create workspace: #{format_changeset_errors(changeset)}"}
      end
    else
      {:error, {:missing_option, opt}} ->
        {:error, "Missing required option --#{opt}"}

      nil ->
        {:error, "Org not found: #{org_slug}"}
    end
  end

  def run_command(%{command: :org_list, options: options}, _project_root) do
    alias ControlKeel.Accounts

    orgs = Accounts.list_orgs()

    payload = %{
      "orgs" =>
        Enum.map(orgs, fn o ->
          o
          |> Map.take([:id, :name, :slug, :status])
          |> Map.put(:budget_cents, Accounts.org_budget_cents(o))
        end)
    }

    lines =
      if orgs == [] do
        ["No orgs configured."]
      else
        rows =
          Enum.map(payload["orgs"], fn o ->
            "  #{o.slug}\t#{o.name}\tbudget=#{o.budget_cents || "uncapped"}\tstatus=#{o.status}"
          end)

        ["Orgs:" | rows]
      end

    reply(options, payload, lines)
  end

  def run_command(%{command: :org_budget_set, options: options, args: [slug]}, _project_root) do
    alias ControlKeel.Accounts

    case Accounts.get_org_by_slug(slug) do
      nil ->
        {:error, "Org not found: #{slug}"}

      org ->
        cents =
          cond do
            options[:clear] -> nil
            is_integer(options[:cents]) -> options[:cents]
            true -> :unset
          end

        case cents do
          :unset ->
            {:error, "Provide either --cents N or --clear"}

          value ->
            case Accounts.set_org_budget_cents(org.id, value) do
              {:ok, _} ->
                reply(options, %{"org" => org.slug, "budget_cents" => value}, [
                  "Org budget updated",
                  "Org: #{org.slug}",
                  "Budget: #{value || "uncapped"}"
                ])

              {:error, reason} ->
                {:error, "Failed: #{inspect(reason)}"}
            end
        end
    end
  end

  def run_command(%{command: :org_budget_show, options: options, args: [slug]}, _project_root) do
    alias ControlKeel.Accounts

    case Accounts.get_org_by_slug(slug) do
      nil ->
        {:error, "Org not found: #{slug}"}

      org ->
        status = Accounts.org_budget_status(org.id)
        breakdown = Accounts.org_workspace_breakdown(org.id)

        header = [
          "Org: #{org.slug}",
          "Budget: #{status.budget_cents || "uncapped"}",
          "Spent: #{status.spent_cents}",
          "Remaining: #{status.remaining_cents || "—"}",
          "Workspaces: #{status.workspace_count}",
          "Over cap: #{status.over_cap?}"
        ]

        rows =
          case breakdown do
            [] ->
              []

            ws ->
              ["Workspace breakdown:"] ++
                Enum.map(ws, &"  #{&1.workspace_slug}\t#{&1.spent_cents}")
          end

        payload = %{
          "org" => org.slug,
          "budget_cents" => status.budget_cents,
          "spent_cents" => status.spent_cents,
          "remaining_cents" => status.remaining_cents,
          "workspace_count" => status.workspace_count,
          "over_cap" => status.over_cap?,
          "workspaces" => breakdown
        }

        reply(options, payload, header ++ rows)
    end
  end

  def run_command(%{command: :org_invite, options: options, args: [slug]}, _project_root) do
    alias ControlKeel.Accounts

    with {:ok, email} <- require_string_option(options[:email], "email"),
         org when not is_nil(org) <- Accounts.get_org_by_slug(slug) do
      user =
        Accounts.get_user_by_email(email) ||
          case Accounts.create_user(%{email: email}) do
            {:ok, u} -> u
            _ -> nil
          end

      cond do
        user == nil ->
          {:error, "Could not find or create user for #{email}"}

        true ->
          role = options[:role] || "member"

          case Accounts.invite_member(user.id, org.id, role: role) do
            {:ok, membership, raw_token} ->
              payload = %{
                "org" => org.slug,
                "email" => user.email,
                "role" => membership.role,
                "invitation_token" => raw_token
              }

              reply(options, payload, [
                "Invitation created",
                "Org: #{org.slug}",
                "User: #{user.email}",
                "Role: #{membership.role}",
                "Invitation token (deliver out of band): #{raw_token}"
              ])

            {:error, changeset} ->
              {:error, "Failed to invite: #{format_changeset_errors(changeset)}"}
          end
      end
    else
      {:error, {:missing_option, opt}} -> {:error, "Missing required option --#{opt}"}
      nil -> {:error, "Org not found: #{slug}"}
    end
  end

  def run_command(%{command: :org_members, options: options, args: [slug]}, _project_root) do
    alias ControlKeel.Accounts

    case Accounts.get_org_by_slug(slug) do
      nil ->
        {:error, "Org not found: #{slug}"}

      org ->
        members =
          Enum.map(Accounts.list_memberships_for_org(org.id), fn m ->
            user = Accounts.get_user(m.user_id)

            %{
              "user_id" => m.user_id,
              "email" => user && user.email,
              "role" => m.role,
              "status" => m.status
            }
          end)

        rows =
          if members == [] do
            ["No members."]
          else
            Enum.map(members, fn m ->
              "  #{m["email"] || "(deleted)"}\trole=#{m["role"]}\tstatus=#{m["status"]}"
            end)
          end

        reply(options, %{"org" => org.slug, "members" => members}, [
          "Members of #{org.slug}:" | rows
        ])
    end
  end

  def run_command(%{command: :service_account_create, options: options}, _project_root) do
    with {:ok, workspace_id} <- require_integer_option(options[:workspace_id], "workspace-id"),
         {:ok, name} <- require_string_option(options[:name], "name"),
         scopes = options[:scopes] || "admin",
         {:ok, %{service_account: account, token: token}} <-
           Platform.create_service_account(workspace_id, %{
             "name" => name,
             "scopes" => scopes
           }) do
      reply(options, Map.put(service_account_payload(account), "token", token), [
        "Created service account ##{account.id} for workspace ##{workspace_id}.",
        "Name: #{account.name}",
        "OAuth client id: #{ProtocolAccess.oauth_client_id(account)}",
        "Scopes: #{Enum.join(ControlKeel.Platform.ServiceAccount.scope_list(account), ", ")}",
        "Token: #{token}"
        | expiry_lines(account)
      ])
    else
      {:error, {:missing_option, option}} ->
        {:error, "Missing required option --#{option}"}

      {:error, reason} ->
        {:error, "Failed to create service account: #{inspect(reason)}"}
    end
  end

  def run_command(%{command: :service_account_list, options: options}, _project_root) do
    with {:ok, workspace_id} <- require_integer_option(options[:workspace_id], "workspace-id") do
      accounts = Platform.list_service_accounts(workspace_id)

      lines =
        if accounts == [] do
          ["No service accounts found for workspace ##{workspace_id}."]
        else
          [
            "Service accounts for workspace ##{workspace_id}:"
            | Enum.map(accounts, fn account ->
                "  ##{account.id} #{account.name} [#{account.status}] client: #{ProtocolAccess.oauth_client_id(account)} scopes: #{Enum.join(ControlKeel.Platform.ServiceAccount.scope_list(account), ", ")}"
              end)
          ]
        end

      reply(
        options,
        %{"service_accounts" => Enum.map(accounts, &service_account_payload/1)},
        lines
      )
    else
      {:error, {:missing_option, option}} ->
        {:error, "Missing required option --#{option}"}
    end
  end

  def run_command(
        %{command: :service_account_revoke, args: [id], options: options},
        _project_root
      ) do
    with {:ok, parsed_id} <- parse_id(id),
         {:ok, account} <- Platform.revoke_agent_identity(parsed_id) do
      reply(options, service_account_payload(account), [
        "Revoked service account ##{account.id}. Audit event recorded."
      ])
    else
      {:error, :invalid_id} ->
        {:error, "Service account id must be an integer."}

      {:error, :not_found} ->
        {:error, "Service account not found."}

      {:error, reason} ->
        {:error, "Failed to revoke service account: #{inspect(reason)}"}
    end
  end

  def run_command(
        %{command: :service_account_rotate, args: [id], options: options},
        _project_root
      ) do
    with {:ok, parsed_id} <- parse_id(id),
         {:ok, %{service_account: account, token: token}} <-
           Platform.rotate_agent_identity_token(parsed_id) do
      reply(options, Map.put(service_account_payload(account), "token", token), [
        "Rotated service account ##{account.id}. Audit event recorded.",
        "OAuth client id: #{ProtocolAccess.oauth_client_id(account)}",
        "Token: #{token}"
        | expiry_lines(account)
      ])
    else
      {:error, :invalid_id} ->
        {:error, "Service account id must be an integer."}

      {:error, :not_found} ->
        {:error, "Service account not found."}

      {:error, reason} ->
        {:error, "Failed to rotate service account: #{inspect(reason)}"}
    end
  end

  def run_command(%{command: :policy_set_create, options: options}, _project_root) do
    with {:ok, org_id} <- require_integer_option(options[:org_id], "org-id"),
         {:ok, name} <- require_string_option(options[:name], "name"),
         {:ok, rules} <- load_rules_payload(options[:rules_file]),
         {:ok, policy_set} <-
           Platform.create_policy_set(%{
             "org_id" => org_id,
             "name" => name,
             "description" => options[:description],
             "rules" => rules
           }) do
      reply(options, policy_set_payload(policy_set), [
        "Created policy set ##{policy_set.id}.",
        "Name: #{policy_set.name}",
        "Rules: #{length(ControlKeel.Platform.PolicySet.rule_entries(policy_set))}"
      ])
    else
      {:error, {:missing_option, option}} ->
        {:error, "Missing required option --#{option}"}

      {:error, reason} ->
        {:error, "Failed to create policy set: #{inspect(reason)}"}
    end
  end

  def run_command(%{command: :policy_set_list, options: options}, _project_root) do
    org_id = options[:org_id]

    case resolve_policy_set_org(org_id, options[:workspace_id]) do
      {:ok, org_id} ->
        workspace_id = options[:workspace_id]
        policy_sets = Platform.list_policy_sets(org_id)

        assignments =
          if workspace_id, do: Platform.list_workspace_policy_sets(workspace_id), else: []

        assignment_lines =
          if workspace_id do
            ["", "Assignments:"] ++
              Enum.map(assignments, fn assignment ->
                "  workspace ##{workspace_id} -> ##{assignment.policy_set_id} #{assignment.policy_set.name} precedence #{assignment.precedence}"
              end)
          else
            []
          end

        payload = %{
          "policy_sets" => Enum.map(policy_sets, &policy_set_payload/1),
          "assignments" =>
            Enum.map(assignments, &Map.take(&1, [:workspace_id, :policy_set_id, :precedence]))
        }

        reply(
          options,
          payload,
          [
            "Policy sets:"
            | Enum.map(policy_sets, fn policy_set ->
                "  ##{policy_set.id} #{policy_set.name} [#{policy_set.status}] #{length(ControlKeel.Platform.PolicySet.rule_entries(policy_set))} rules"
              end)
          ] ++ assignment_lines
        )

      {:error, message} ->
        {:error, message}
    end
  end

  def run_command(
        %{command: :policy_set_apply, args: [workspace_id, policy_set_id], options: options},
        _project_root
      ) do
    with {:ok, parsed_workspace_id} <- parse_id(workspace_id),
         {:ok, parsed_policy_set_id} <- parse_id(policy_set_id),
         {:ok, assignment} <-
           Platform.apply_policy_set(parsed_workspace_id, parsed_policy_set_id, %{
             "precedence" => options[:precedence] || 100,
             "enabled" => true
           }) do
      reply(options, Map.take(assignment, [:workspace_id, :policy_set_id, :precedence]), [
        "Applied policy set ##{assignment.policy_set_id} to workspace ##{assignment.workspace_id}.",
        "Precedence: #{assignment.precedence}"
      ])
    else
      {:error, :invalid_id} ->
        {:error, "Workspace id and policy set id must be integers."}

      {:error, reason} ->
        {:error, "Failed to apply policy set: #{inspect(reason)}"}
    end
  end

  def run_command(%{command: :webhook_create, options: options}, _project_root) do
    with {:ok, workspace_id} <- require_integer_option(options[:workspace_id], "workspace-id"),
         {:ok, name} <- require_string_option(options[:name], "name"),
         {:ok, url} <- require_string_option(options[:url], "url"),
         events <- options[:events] || Enum.join(Platform.webhook_events(), ","),
         {:ok, webhook} <-
           Platform.create_webhook(workspace_id, %{
             "name" => name,
             "url" => url,
             "secret" => options[:secret],
             "subscribed_events" => events
           }) do
      reply(options, webhook_payload(webhook), [
        "Created webhook ##{webhook.id} for workspace ##{workspace_id}.",
        "Events: #{Enum.join(ControlKeel.Platform.IntegrationWebhook.event_list(webhook), ", ")}"
      ])
    else
      {:error, {:missing_option, option}} ->
        {:error, "Missing required option --#{option}"}

      {:error, reason} ->
        {:error, "Failed to create webhook: #{inspect(reason)}"}
    end
  end

  def run_command(%{command: :webhook_list, options: options}, _project_root) do
    with {:ok, workspace_id} <- require_integer_option(options[:workspace_id], "workspace-id") do
      webhooks = Platform.list_webhooks(workspace_id)
      deliveries = Platform.list_deliveries(workspace_id)

      payload = %{
        "webhooks" => Enum.map(webhooks, &webhook_payload/1),
        "deliveries" => Enum.map(deliveries, &Map.take(&1, [:id, :event, :status, :attempts]))
      }

      reply(
        options,
        payload,
        [
          "Webhooks for workspace ##{workspace_id}:"
          | Enum.map(webhooks, fn webhook ->
              "  ##{webhook.id} #{webhook.name} [#{webhook.status}] #{webhook.url}"
            end)
        ] ++
          ["", "Recent deliveries:"] ++
          Enum.map(deliveries, fn delivery ->
            "  ##{delivery.id} #{delivery.event} [#{delivery.status}] attempts #{delivery.attempts}"
          end)
      )
    else
      {:error, {:missing_option, option}} ->
        {:error, "Missing required option --#{option}"}
    end
  end

  def run_command(%{command: :webhook_replay, args: [id], options: options}, _project_root) do
    with {:ok, parsed_id} <- parse_id(id),
         {:ok, delivery} <- Platform.replay_webhook(parsed_id) do
      payload = %{
        "webhook_id" => parsed_id,
        "delivery" => Map.take(delivery, [:id, :event, :status, :attempts])
      }

      reply(options, payload, [
        "Replayed webhook ##{parsed_id}.",
        "Latest delivery status: #{delivery.status}"
      ])
    else
      {:error, :invalid_id} ->
        {:error, "Webhook id must be an integer."}

      {:error, :not_found} ->
        {:error, "Webhook or delivery not found."}

      {:error, reason} ->
        {:error, "Failed to replay webhook: #{inspect(reason)}"}
    end
  end

  def run_command(%{command: :govern_bind_github, options: options}, _project_root) do
    with {:ok, workspace_id} <- require_integer_option(options[:workspace_id], "workspace-id"),
         {:ok, owner} <- require_string_option(options[:owner], "owner"),
         {:ok, repo} <- require_string_option(options[:repo], "repo") do
      opts =
        []
        |> maybe_put_kw(:default_branch, options[:default_branch])
        |> maybe_put_kw(:installation_id, options[:installation_id])

      case Mission.bind_github_repo(workspace_id, owner, repo, opts) do
        {:ok, binding} ->
          reply(options, github_repo_payload(binding), [
            "Bound GitHub repository to workspace #{workspace_id}.",
            "Repo: #{binding.owner}/#{binding.repo}",
            "URL:  https://github.com/#{binding.owner}/#{binding.repo}",
            "Default branch: #{binding.default_branch || "(unset)"}",
            "Installation: #{binding.installation_id || "(unauthenticated)"}"
          ])

        {:error, %Ecto.Changeset{} = cs} ->
          {:error, "Failed to bind repo: #{format_changeset_errors(cs)}"}
      end
    else
      {:error, {:missing_option, opt}} -> {:error, "Missing required option --#{opt}"}
    end
  end

  def run_command(%{command: :govern_unbind_github, options: options}, _project_root) do
    with {:ok, workspace_id} <- require_integer_option(options[:workspace_id], "workspace-id"),
         {:ok, owner} <- require_string_option(options[:owner], "owner"),
         {:ok, repo} <- require_string_option(options[:repo], "repo") do
      case Mission.unbind_github_repo(workspace_id, owner, repo) do
        {:ok, _} ->
          payload = %{"workspace_id" => workspace_id, "owner" => owner, "repo" => repo}
          reply(options, payload, ["Unbound #{owner}/#{repo} from workspace #{workspace_id}."])

        {:error, :not_found} ->
          {:error, "No binding found for #{owner}/#{repo} on workspace #{workspace_id}."}
      end
    else
      {:error, {:missing_option, opt}} -> {:error, "Missing required option --#{opt}"}
    end
  end

  def run_command(%{command: :govern_list_github, options: options}, _project_root) do
    with {:ok, workspace_id} <- require_integer_option(options[:workspace_id], "workspace-id") do
      case Mission.list_github_repos(workspace_id) do
        [] ->
          reply(options, %{"repos" => []}, [
            "No GitHub repos bound to workspace #{workspace_id}."
          ])

        bindings ->
          rows =
            Enum.map(bindings, fn b ->
              "  #{b.owner}/#{b.repo}#{format_default_branch(b.default_branch)}#{format_installation(b.installation_id)}"
            end)

          reply(options, %{"repos" => Enum.map(bindings, &github_repo_payload/1)}, [
            "GitHub repos bound to workspace #{workspace_id}:" | rows
          ])
      end
    else
      {:error, {:missing_option, opt}} -> {:error, "Missing required option --#{opt}"}
    end
  end

  def run_command(%{command: :cloud_sync_push, options: options}, _project_root) do
    case ControlKeel.Cloud.SyncEngine.force_sync() do
      {:ok, %{push: %{error: reason}}} ->
        {:error, "Cloud push failed: #{inspect(reason)}"}

      {:ok, %{push: %{pushed: n}}} ->
        reply(options, %{"pushed" => n}, ["Pushed #{n} record(s) to cloud."])

      {:error, :not_configured} ->
        {:error, "Cloud sync endpoint not configured. Set cloud_sync_endpoint first."}

      {:error, :not_enrolled} ->
        {:error, "Cloud sync not configured. Run `controlkeel cloud connect` first."}

      {:error, :already_syncing} ->
        {:error, "Sync already in progress. Try again in a moment."}

      {:error, reason} ->
        {:error, "Cloud push failed: #{inspect(reason)}"}
    end
  end

  def run_command(%{command: :cloud_sync_pull, options: options}, _project_root) do
    case ControlKeel.Cloud.SyncEngine.force_sync() do
      {:ok, %{pull: %{error: reason}}} ->
        {:error, "Cloud pull failed: #{inspect(reason)}"}

      {:ok, %{pull: pull_result}} ->
        applied = Map.get(pull_result, :inserted, 0) + Map.get(pull_result, :updated, 0)

        reply(options, %{"applied" => applied}, [
          "Pulled and applied #{applied} record(s) from cloud."
        ])

      {:error, :not_configured} ->
        {:error, "Cloud sync endpoint not configured. Set cloud_sync_endpoint first."}

      {:error, :not_enrolled} ->
        {:error, "Cloud sync not configured. Run `controlkeel cloud connect` first."}

      {:error, :already_syncing} ->
        {:error, "Sync already in progress. Try again in a moment."}

      {:error, reason} ->
        {:error, "Cloud pull failed: #{inspect(reason)}"}
    end
  end

  def run_command(%{command: :cloud_sync_migrate, options: _options}, _project_root) do
    {:ok,
     [
       "Cloud sync schema migrations (external_id, synced_at, lock_version) are managed by Ecto.",
       "Run `mix ecto.migrate` to apply any pending migrations.",
       "Run `mix ecto.migrations` to see current status."
     ]}
  end

  def run_command(%{command: :selfhost_pack, options: options}, project_root) do
    root = resolve_project_root(options, project_root)
    pack_opts = Enum.reject([output: options[:output]], fn {_, v} -> is_nil(v) end)

    case ControlKeel.Ops.SelfHost.pack(root, pack_opts) do
      {:ok, %{path: path, sha256: sha256}} ->
        reply(options, %{"path" => path, "sha256" => sha256}, [
          "Air-gapped bundle written: #{path}",
          "SHA256: #{sha256}",
          "",
          "Ship this file to your air-gapped host. See INSTALL.md for boot instructions."
        ])

      {:error, reason} ->
        {:error, reason}
    end
  end

  def run_command(%{command: :selfhost_verify, options: options}, _project_root) do
    result = ControlKeel.Ops.SelfHost.verify_environment()

    header = [
      "ControlKeel self-host verify",
      "Ready: #{result.ready?}",
      "Runtime mode: #{result.repo.mode}",
      "Cloud repo enabled: #{result.repo.cloud_repo_enabled?}",
      "Repo reachable: #{result.repo.repo_reachable?}#{format_repo_error(result.repo.error)}",
      "",
      "Required environment:"
    ]

    required_rows =
      Enum.map(result.required_env, fn check ->
        badge = if check.present?, do: "ok  ", else: "MISS"
        "  [#{badge}] #{check.name}#{format_value_hint(check.value_hint)}"
      end)

    recommended_rows =
      ["", "Recommended environment:"] ++
        Enum.map(result.recommended_env, fn check ->
          badge = if check.present?, do: "ok  ", else: "-   "
          "  [#{badge}] #{check.name}#{format_value_hint(check.value_hint)}"
        end)

    lines = header ++ required_rows ++ recommended_rows

    payload = %{
      "ready" => result.ready?,
      "runtime_mode" => result.repo.mode,
      "cloud_repo_enabled" => result.repo.cloud_repo_enabled?,
      "repo_reachable" => result.repo.repo_reachable?,
      "repo_error" => result.repo.error,
      "required_env" => Enum.map(result.required_env, &env_check_payload/1),
      "recommended_env" => Enum.map(result.recommended_env, &env_check_payload/1)
    }

    if result.ready? do
      reply(options, payload, lines)
    else
      reply_error(options, Enum.join(lines, "\n"), payload)
    end
  end

  def run_command(%{command: :selfhost_manifest, options: options}, _project_root) do
    paths = ControlKeel.Ops.SelfHost.bundle_manifest()

    reply(
      options,
      %{"paths" => paths},
      ["Air-gapped bundle manifest:"] ++ Enum.map(paths, &"  #{&1}")
    )
  end

  def run_command(%{command: :selfhost_install_guide, options: _options}, _project_root) do
    {:ok, [ControlKeel.Ops.SelfHost.install_guide()]}
  end

  defp service_account_payload(account) do
    %{
      "id" => account.id,
      "workspace_id" => account.workspace_id,
      "name" => account.name,
      "status" => account.status,
      "oauth_client_id" => ProtocolAccess.oauth_client_id(account),
      "scopes" => ControlKeel.Platform.ServiceAccount.scope_list(account),
      "expires_at" => account.expires_at,
      "previous_token_expires_at" => account.previous_token_expires_at
    }
  end

  defp policy_set_payload(policy_set) do
    %{
      "id" => policy_set.id,
      "name" => policy_set.name,
      "status" => policy_set.status,
      "rule_count" => length(ControlKeel.Platform.PolicySet.rule_entries(policy_set))
    }
  end

  defp webhook_payload(webhook) do
    %{
      "id" => webhook.id,
      "workspace_id" => webhook.workspace_id,
      "name" => webhook.name,
      "status" => webhook.status,
      "url" => webhook.url,
      "events" => ControlKeel.Platform.IntegrationWebhook.event_list(webhook)
    }
  end

  defp github_repo_payload(binding) do
    Map.take(binding, [:workspace_id, :owner, :repo, :default_branch, :installation_id])
  end

  defp env_check_payload(check), do: %{"name" => check.name, "present" => check.present?}

  defp maybe_create_default_workspace(org, options) do
    create? =
      case options[:default_workspace] do
        true -> true
        false -> false
        # A prompt would end up inside the JSON, so take its default answer.
        _ -> Output.json_option?(options) or prompt_default_workspace?()
      end

    if create? do
      slug = "default-ws-" <> random_alnum(5)

      Mission.create_workspace(%{
        name: "Default Workspace",
        slug: slug,
        industry: "general",
        agent: "claude",
        budget_cents: 0,
        compliance_profile: "general",
        status: "active",
        org_id: org.id
      })
    else
      :skip
    end
  end

  defp prompt_default_workspace? do
    answer =
      IO.gets("Create a default workspace? [Y/n]: ")
      |> case do
        :eof -> ""
        {:error, _} -> ""
        input -> String.downcase(String.trim(input))
      end

    answer not in ["n", "no"]
  end

  defp random_alnum(n) do
    "abcdefghijklmnopqrstuvwxyz0123456789"
    |> String.graphemes()
    |> Enum.take_random(n)
    |> Enum.join()
  end

  # Policy sets are org-owned: listing requires an org resolved either
  # directly via --org-id or from the --workspace-id the caller passes.
  defp resolve_policy_set_org(nil, nil),
    do: {:error, "Policy sets are org-owned: pass --org-id or --workspace-id."}

  defp resolve_policy_set_org(org_id, _workspace_id) when is_integer(org_id),
    do: {:ok, org_id}

  defp resolve_policy_set_org(nil, workspace_id) when is_integer(workspace_id) do
    case Repo.get(Mission.Workspace, workspace_id) do
      nil -> {:error, "Workspace not found."}
      workspace -> {:ok, workspace.org_id}
    end
  end

  defp expiry_lines(account) do
    for {label, at} <- [
          {"Expires", account.expires_at},
          {"Old token works until", account.previous_token_expires_at}
        ],
        at != nil,
        do: "#{label}: #{DateTime.to_iso8601(at)}"
  end
end
