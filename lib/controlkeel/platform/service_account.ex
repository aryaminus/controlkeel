defmodule ControlKeel.Platform.ServiceAccount do
  use Ecto.Schema
  import Ecto.Changeset

  alias ControlKeel.Authz.Scopes
  alias ControlKeel.Mission.Workspace
  alias ControlKeel.Platform.TaskRun
  alias ControlKeel.Utils

  schema "service_accounts" do
    field :name, :string
    field :token_hash, :string, redact: true
    # The token replaced by the last rotation, while it still works. Not cast:
    # the API passes client params to `changeset/2`.
    field :previous_token_hash, :string, redact: true
    field :previous_token_expires_at, :utc_datetime
    # Set when this request signed in with the previous token.
    field :superseded_token, :boolean, virtual: true, default: false
    field :scopes, :map, default: %{"values" => []}
    field :status, :string, default: "active"
    field :last_used_at, :utc_datetime
    field :expires_at, :utc_datetime
    field :rotated_at, :utc_datetime
    # Trusted ownership, set ONLY by Platform.create_service_account/3 from the
    # authenticated caller (the context function overwrites any client-supplied
    # value). Used by DataLifecycle to revoke credentials when their creator is
    # erased. Never derive ownership from `metadata` - it is client-castable.
    field :created_by_user_id, :integer
    field :metadata, :map, default: %{}

    belongs_to :workspace, Workspace
    has_many :task_runs, TaskRun

    timestamps(type: :utc_datetime)
  end

  def changeset(service_account, attrs) do
    attrs =
      attrs
      |> Utils.stringify_keys()
      |> normalize_scopes()

    service_account
    |> cast(attrs, [
      :workspace_id,
      :name,
      :token_hash,
      :scopes,
      :status,
      :last_used_at,
      :expires_at,
      :rotated_at,
      :created_by_user_id,
      :metadata
    ])
    |> validate_required([:workspace_id, :name, :token_hash, :scopes, :status, :metadata])
    |> validate_inclusion(:status, ["active", "revoked", "disabled"])
    |> validate_scopes()
    |> assoc_constraint(:workspace)
    |> unique_constraint(:token_hash)
  end

  defp validate_scopes(changeset) do
    validate_change(changeset, :scopes, fn :scopes, scopes ->
      values = Map.get(scopes, "values", [])

      case Enum.reject(values, &Scopes.valid?/1) do
        [] ->
          []

        invalid ->
          [scopes: "contains unknown scopes: #{Enum.join(invalid, ", ")}"]
      end
    end)
  end

  def scope_list(%__MODULE__{scopes: %{"values" => values}}) when is_list(values), do: values
  def scope_list(%__MODULE__{scopes: _}), do: []

  def active?(%__MODULE__{status: "active"}), do: true
  def active?(%__MODULE__{}), do: false

  @doc """
  True when the credential's expiry has been reached. A `nil` `expires_at`
  never expires, which is the default for accounts provisioned before expiry
  was supported.
  """
  def expired?(%__MODULE__{expires_at: nil}), do: false

  def expired?(%__MODULE__{expires_at: %DateTime{} = expires_at}),
    do: DateTime.compare(expires_at, DateTime.utc_now()) != :gt

  def expired?(%__MODULE__{}), do: false

  @doc """
  True when the account may authenticate: status is active *and* the
  credential has not expired. Every authentication path must gate on this
  instead of `active?/1`, which ignores expiry.
  """
  def usable?(%__MODULE__{} = account), do: active?(account) and not expired?(account)

  @doc "True while the token replaced by the last rotation still works."
  def previous_token_valid?(%__MODULE__{previous_token_hash: hash, previous_token_expires_at: at})
      when is_binary(hash) and not is_nil(at),
      do: DateTime.after?(at, DateTime.utc_now())

  def previous_token_valid?(%__MODULE__{}), do: false

  @doc "Days without use after which an account counts as dormant."
  def dormant_days,
    do:
      :controlkeel |> Application.get_env(:service_accounts, []) |> Keyword.get(:dormant_days, 90)

  @doc """
  True when the account has not been used for `dormant_days/0`. Creating it or
  rotating its token counts as use.
  """
  def dormant?(%__MODULE__{} = account) do
    last_active =
      [account.last_used_at, account.rotated_at, account.inserted_at]
      |> Enum.reject(&is_nil/1)
      |> Enum.max(DateTime, fn -> nil end)

    last_active != nil and DateTime.diff(DateTime.utc_now(), last_active, :day) >= dormant_days()
  end

  defp normalize_scopes(attrs) when is_map(attrs) do
    case Map.get(attrs, "scopes") do
      nil ->
        attrs

      value ->
        scopes =
          value
          |> List.wrap()
          |> Enum.flat_map(fn
            values when is_list(values) -> values
            values when is_binary(values) -> String.split(values, ~r/[\s,]+/, trim: true)
            other -> [other]
          end)
          |> Enum.map(&to_string/1)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        Map.put(attrs, "scopes", %{"values" => scopes})
    end
  end
end
