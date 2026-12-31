defmodule ControlKeel.Mission.CommandApproval do
  @moduledoc """
  A person's permission to run one exact blocked shell command for a short time.

  Approving a finding is not permission: agents can approve findings, and can
  write their metadata. Rows here are created only by `CkValidate` when it
  blocks a command, and approved only by `controlkeel allow`, which needs a
  person at a terminal.
  """

  use Ecto.Schema

  import Ecto.Query

  alias ControlKeel.Mission.{Finding, Session}
  alias ControlKeel.Policy.PackLoader
  alias ControlKeel.Repo

  @minutes 15

  schema "command_approvals" do
    field :content_sha256, :string
    field :content_bytes, :integer
    field :rule_ids, {:array, :string}, default: []
    field :approved_at, :utc_datetime
    field :approved_by, :string
    field :expires_at, :utc_datetime
    field :use_count, :integer, default: 0
    belongs_to :session, Session

    timestamps(type: :utc_datetime)
  end

  def minutes, do: @minutes

  @doc """
  Only the baseline scanner rules can be allowed. Destructive commands, budgets
  and an organization's own policies can't.
  """
  def allowable?([]), do: false

  def allowable?(rule_ids) do
    baseline = "baseline" |> PackLoader.load!() |> MapSet.new(& &1.id)
    Enum.all?(rule_ids, &MapSet.member?(baseline, &1))
  end

  @doc "Records a blocked command. Any earlier permission for it ends."
  def record_block(session_id, sha256, bytes, rule_ids) do
    changes = [rule_ids: rule_ids, approved_at: nil, approved_by: nil, expires_at: nil]

    Repo.insert(
      struct(
        %__MODULE__{session_id: session_id, content_sha256: sha256, content_bytes: bytes},
        changes
      ),
      on_conflict: [set: [updated_at: now()] ++ changes],
      conflict_target: [:session_id, :content_sha256]
    )
  end

  @doc "The blocked command that a finding came from."
  def for_finding(%Finding{session_id: session_id, metadata: metadata}) do
    case metadata do
      %{"content_sha256" => sha256} when is_binary(sha256) ->
        Repo.get_by(__MODULE__, session_id: session_id, content_sha256: sha256)

      _ ->
        nil
    end
  end

  def approve(%__MODULE__{} = blocked, approved_by) do
    if allowable?(blocked.rule_ids) do
      blocked
      |> Ecto.Changeset.change(
        approved_at: now(),
        approved_by: approved_by,
        expires_at: DateTime.add(now(), @minutes, :minute)
      )
      |> Repo.update()
    else
      {:error, :not_allowable}
    end
  end

  @doc """
  Whether a person has allowed this exact command for all of these rules. Counts
  the use.
  """
  def use_permission(session_id, sha256, rule_ids) do
    query =
      from a in __MODULE__,
        where:
          a.session_id == ^session_id and a.content_sha256 == ^sha256 and
            not is_nil(a.approved_at) and a.expires_at > ^now()

    with %__MODULE__{} = approval <- Repo.one(query),
         true <- allowable?(rule_ids) and rule_ids -- approval.rule_ids == [] do
      Repo.update_all(from(a in __MODULE__, where: a.id == ^approval.id), inc: [use_count: 1])
      true
    else
      _ -> false
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
