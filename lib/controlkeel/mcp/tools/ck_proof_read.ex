defmodule ControlKeel.MCP.Tools.CkProofRead do
  @moduledoc false

  alias ControlKeel.Cloud.Redactor
  alias ControlKeel.MCP.Arguments
  alias ControlKeel.Mission
  alias ControlKeel.Mission.ProofBundle

  @max_listed 50

  def call(arguments) when is_map(arguments) do
    with {:ok, task_id} <- Arguments.optional_integer(arguments, "task_id"),
         {:ok, proof_id} <- Arguments.optional_integer(arguments, "proof_id"),
         {:ok, session} <- fetch_session(arguments) do
      read(session.id, proof_id, task_id)
    end
  end

  def call(_arguments), do: {:error, {:invalid_arguments, "Tool arguments must be an object"}}

  # Hosted MCP sets `workspace_id` to the caller's own workspace.
  defp fetch_session(arguments) do
    with {:ok, session} <- Arguments.fetch_session(arguments) do
      if Map.get(arguments, "workspace_id", session.workspace_id) == session.workspace_id,
        do: {:ok, session},
        else: {:error, {:invalid_arguments, "Session not found"}}
    end
  end

  defp read(session_id, nil, nil) do
    proofs = session_id |> Mission.latest_proof_bundles_for_session() |> Map.values()

    {:ok,
     %{
       "session_id" => session_id,
       "total" => length(proofs),
       "proofs" =>
         proofs
         |> Enum.sort_by(& &1.id, :desc)
         |> Enum.take(@max_listed)
         |> Enum.map(&summary/1)
     }}
  end

  defp read(session_id, proof_id, task_id) do
    proof =
      if proof_id,
        do: Mission.get_proof_bundle(proof_id),
        else: Mission.latest_proof_bundle_for_task(task_id)

    case proof do
      %ProofBundle{session_id: ^session_id} when task_id in [nil, proof.task_id] ->
        bundle = Redactor.redact_value(proof.bundle)

        {:ok, %{"session_id" => session_id, "proof" => Map.put(summary(proof), "bundle", bundle)}}

      _missing_or_foreign ->
        {:error, {:invalid_arguments, "Proof not found"}}
    end
  end

  defp summary(proof) do
    %{
      "id" => proof.id,
      "task_id" => proof.task_id,
      "version" => proof.version,
      "status" => proof.status,
      "risk_score" => proof.risk_score,
      "deploy_ready" => proof.deploy_ready,
      "open_findings_count" => proof.open_findings_count,
      "blocked_findings_count" => proof.blocked_findings_count,
      "approved_findings_count" => proof.approved_findings_count,
      "generated_at" => proof.generated_at
    }
  end
end
