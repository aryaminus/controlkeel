defmodule ControlKeel.Mission.CommandApproval do
  @moduledoc """
  A person's permission to run one exact blocked shell command for a short time.

  Approving a finding is not permission: agents can approve findings, and can
  write their metadata. Rows here are created only by `CkValidate` when it
  blocks a command. They are approved by `controlkeel allow`, which needs a person
  at a terminal, or by `ck_allow_command`, which has the agent's app ask the person.
  """

  use Ecto.Schema

  import Ecto.Query

  alias ControlKeel.Mission
  alias ControlKeel.Mission.{Finding, FindingAuditEvent, Session}
  alias ControlKeel.Policy.PackLoader
  alias ControlKeel.Repo

  @minutes 15
  @max_findings 100

  schema "command_approvals" do
    field :content_sha256, :string
    field :content_bytes, :integer
    field :rule_ids, {:array, :string}, default: []
    field :finding_ids, {:array, :integer}, default: []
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
    baseline = MapSet.new(baseline_rules(), & &1.id)
    Enum.all?(rule_ids, &MapSet.member?(baseline, &1))
  end

  @doc """
  Records a blocked command and the findings it produced, including those from
  earlier blocks of the same command. Any earlier permission for it ends.
  """
  def record_block(session_id, sha256, bytes, rule_ids, finding_ids) do
    earlier = Repo.get_by(__MODULE__, session_id: session_id, content_sha256: sha256)

    finding_ids =
      Enum.take(finding_ids ++ ((earlier && earlier.finding_ids) || []), @max_findings)

    changes = [
      rule_ids: rule_ids,
      finding_ids: finding_ids,
      approved_at: nil,
      approved_by: nil,
      expires_at: nil
    ]

    Repo.insert(
      struct(
        %__MODULE__{session_id: session_id, content_sha256: sha256, content_bytes: bytes},
        changes
      ),
      on_conflict: [set: [updated_at: now()] ++ changes],
      conflict_target: [:session_id, :content_sha256]
    )
  end

  @doc """
  The blocked command that a finding came from. Only findings recorded
  when it was blocked count: an agent can file one with any hash in its metadata.
  """
  def for_finding(%Finding{id: id, session_id: session_id, metadata: metadata} = finding) do
    with %{"content_sha256" => sha256} when is_binary(sha256) <- metadata,
         %__MODULE__{} = blocked <-
           Repo.get_by(__MODULE__, session_id: session_id, content_sha256: sha256),
         true <- id in blocked.finding_ids and finding.rule_id in blocked.rule_ids do
      blocked
    else
      _ -> nil
    end
  end

  @doc "What each rule says, from the policy pack rather than the finding."
  def explain(%__MODULE__{rule_ids: rule_ids}) do
    for rule <- baseline_rules(), rule.id in rule_ids do
      "#{rule.id}: #{rule.plain_message}"
    end
  end

  @doc """
  Allows the command, keeps an append-only record of who did, and approves the
  findings that blocked it.
  """
  def approve(%__MODULE__{} = blocked, %Finding{} = finding, approved_by, source \\ "terminal") do
    if allowable?(blocked.rule_ids) do
      Repo.transaction(fn ->
        with {:ok, approval} <- grant(blocked, approved_by),
             {:ok, _event} <- record_allowed(approval, finding, approved_by, source),
             :ok <- approve_findings(approval, approved_by, source) do
          approval
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    else
      {:error, :not_allowable}
    end
  end

  # The person may take minutes to answer. If the command was blocked again for
  # other rules meanwhile, they haven't seen those, so the answer doesn't count.
  defp grant(%{id: id, rule_ids: rule_ids}, approved_by) do
    query =
      from a in __MODULE__, where: a.id == ^id and a.rule_ids == type(^rule_ids, a.rule_ids)

    changes = [
      approved_at: now(),
      approved_by: approved_by,
      expires_at: DateTime.add(now(), @minutes, :minute)
    ]

    case Repo.update_all(query, set: changes) do
      {1, _} -> {:ok, Repo.get!(__MODULE__, id)}
      {0, _} -> {:error, :changed}
    end
  end

  # The row is reset when the command is blocked again, so the lasting record of
  # who allowed it is an audit event.
  defp record_allowed(approval, finding, approved_by, source) do
    %FindingAuditEvent{}
    |> FindingAuditEvent.changeset(%{
      finding_id: finding.id,
      event_type: "command_allowed",
      previous_status: finding.status,
      new_status: "approved",
      reason: "sha256:#{approval.content_sha256}",
      actor_source: source,
      actor_identifier: approved_by,
      recorded_at: now()
    })
    |> Repo.insert()
  end

  # Only the findings recorded when this command was blocked. Others can share its
  # hash: the same text checked as code, or one filed by an agent. An earlier
  # block can also have had rules that this permission doesn't cover.
  defp approve_findings(approval, approved_by, source) do
    approval.session_id
    |> Mission.list_session_findings(%{status: "blocked"})
    |> Enum.filter(&(&1.id in approval.finding_ids and &1.rule_id in approval.rule_ids))
    |> Enum.reduce_while(:ok, fn finding, :ok ->
      opts = [actor_source: source, actor_identifier: approved_by, reason: "command allowed"]

      case Mission.approve_finding(finding, opts) do
        {:ok, _finding} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Whether a person has allowed this exact command for all of these rules. Counts
  the use.
  """
  def permitted?(session_id, sha256, rule_ids) do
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

  # Without the pack nothing can be allowed. It must not raise: that would lose
  # the block, and the hook lets commands through when validation fails.
  defp baseline_rules do
    case PackLoader.load("baseline") do
      {:ok, rules} -> rules
      {:error, _reason} -> []
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
