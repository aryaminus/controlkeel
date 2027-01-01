defmodule ControlKeel.Authz.Scopes do
  @moduledoc """
  Canonical authorization scope registry shared across `/api/v1`, MCP, and A2A.

  Provides a single source of truth for valid service-account scopes, plus
  singular/plural alias resolution so legacy MCP scopes (`finding:write`,
  `review:read`, `review:write`) and `/api/v1` scopes (`findings:write`,
  `reviews:read`, `reviews:write`) interoperate cleanly.
  """

  @canonical_scopes ~w(
    *
    admin
    mcp:access
    a2a:access
    audit:read
    audit:export
    budget:read
    budget:write
    context:read
    cost:read
    delegate:run
    findings:read
    findings:write
    memory:read
    memory:write
    outcome:read
    outcome:write
    policy_sets:read
    policy_sets:write
    proofs:read
    regression:write
    reviews:read
    reviews:write
    review:write
    review:respond
    route:read
    service_accounts:read
    service_accounts:write
    sessions:read
    sessions:write
    skills:read
    skills:write
    tasks:claim
    tasks:execute
    tasks:read
    tasks:report
    validate:run
    webhooks:read
    webhooks:write
    workspace:read
    workspace:write
  )

  @aliases %{
    "finding:read" => "findings:read",
    "finding:write" => "findings:write",
    "review:read" => "reviews:read"
  }

  @valid_set MapSet.new(@canonical_scopes ++ Map.keys(@aliases))

  @doc "All canonical scope names."
  def all, do: @canonical_scopes

  @doc "Alias map from deprecated singular names to canonical plural names."
  def aliases, do: @aliases

  @doc "Returns true if `scope` is a known canonical scope or supported alias."
  def valid?(scope) when is_binary(scope), do: MapSet.member?(@valid_set, scope)
  def valid?(_), do: false

  @doc "Resolves a supported alias to its canonical scope name."
  def canonicalize(scope) when is_binary(scope), do: Map.get(@aliases, scope, scope)
  def canonicalize(scope), do: scope

  @doc """
  Returns true when `granted_scopes` satisfies `required_scope` (accounting for
  `admin`/`*` wildcards and singular/plural aliases).
  """
  def matches?(granted_scopes, required_scope)
      when is_list(granted_scopes) and is_binary(required_scope) do
    canonical_required = canonicalize(required_scope)

    canonical_required in ["*", "admin"] or
      Enum.any?(granted_scopes, fn granted ->
        canonical_granted = canonicalize(granted)
        canonical_granted in ["*", "admin"] or canonical_granted == canonical_required
      end)
  end

  def matches?(_, _), do: false

  @doc """
  Returns true when a holder of `granted_scopes` may hand out every one of
  `requested_scopes`: it holds each of them itself, or holds `admin`/`*`.
  """
  def covers?(granted_scopes, requested_scopes) do
    granted = Enum.map(granted_scopes, &canonicalize/1)

    Enum.any?(granted, &(&1 in ["*", "admin"])) or
      Enum.all?(requested_scopes, &(canonicalize(&1) in granted))
  end
end
