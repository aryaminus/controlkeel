defmodule ControlKeelWeb.CloudWorkspaceController do
  @moduledoc """
  Public enrolment endpoint for new workspaces joining the multi-tenant
  control plane.

  Wire protocol:

      POST /cloud/v1/workspaces/register
      Content-Type: application/json

      {
        "workspace_id": "ws_...",
        "algorithm": "ed25519",
        "public_key": "<base64>",
        "name": "my-laptop",          // optional
        "invite_token": "<token>",    // optional — binds workspace to an org
        "proof": {
          "payload":  "<base64url JSON>",
          "signature":"<base64url ed25519>"
        }
      }

  The endpoint is intentionally unauthenticated at the HTTP layer. Trust is
  established by `ControlKeel.Cloud.Enrollment.verify/1` which checks the
  embedded proof-of-possession signature against the supplied public key.

  Responses:

    - `201 Created` on first enrolment
    - `200 OK` when a live (non-revoked) registration is refreshed —
      idempotent re-enrolment of an existing workspace_id
    - `400 Bad Request` on malformed envelope, missing fields, or unsupported algorithm
    - `401 Unauthorized` on proof signature failure
    - `409 Conflict` on fingerprint clash with a different workspace_id, or on
      re-enrolment of a revoked registration (`workspace_registration_revoked`).
      Revocation is terminal — re-enrolment never resurrects a revoked key, even
      for a caller still holding the old private key. Re-provisioning is an
      explicit operator action: the device enrols afresh as a new registration
      with a new invitation (see Organization Settings → Devices).
    - `422 Unprocessable Entity` on persistence errors
  """

  use ControlKeelWeb, :controller

  alias ControlKeel.Accounts
  alias ControlKeel.Cloud.Enrollment
  alias ControlKeel.Cloud.Workspace.Key
  alias ControlKeel.Cloud.Workspace.KeyRegistry
  alias ControlKeel.Repo

  def register(conn, params) do
    with {:ok, verified} <- Enrollment.verify(params),
         :ok <- ensure_fingerprint_unused(verified),
         :ok <- ensure_workspace_enrollable(verified),
         {:ok, key, status} <- enroll_with_invite_transaction(verified) do
      conn
      |> put_status(status)
      |> json(summary(key))
    else
      {:error, :proof_signature_invalid} ->
        unauthorized(conn, "proof_signature_invalid")

      {:error, reason} when reason in [:malformed, :missing_fields] ->
        bad_request(conn, reason)

      {:error, reason}
      when reason in [
             :unsupported_algorithm,
             :public_key_invalid,
             :proof_expired,
             :proof_future_dated,
             :proof_payload_mismatch
           ] ->
        bad_request(conn, reason)

      {:error, :invalid_invite} ->
        bad_request(conn, "invalid_invite_token")

      {:error, :fingerprint_conflict} ->
        conflict(conn, "fingerprint_belongs_to_other_workspace")

      {:error, :revoked} ->
        # This workspace's registration was revoked. Re-enrollment must not
        # silently undo that, even for a caller that still holds the old key.
        conflict(conn, "workspace_registration_revoked")

      {:error, :key_mismatch} ->
        conflict(conn, "workspace_key_mismatch")

      {:error, %Ecto.Changeset{} = cs} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "persistence_failed", details: format_changeset(cs)})
    end
  end

  defp enroll_with_invite_transaction(verified) do
    case Repo.transaction(fn ->
           with {:ok, invite} <- resolve_invite(verified.invite_token),
                {:ok, key, status} <- enroll(verified, invite) do
             {key, status}
           else
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, {key, status}} -> {:ok, key, status}
      {:error, reason} -> {:error, reason}
    end
  end

  defp resolve_invite(nil), do: {:ok, %{org_id: nil, mission_workspace_id: nil}}
  defp resolve_invite(""), do: {:ok, %{org_id: nil, mission_workspace_id: nil}}

  defp resolve_invite(token) when is_binary(token) do
    # Consuming lookup: one invitation binds exactly one cloud workspace key.
    # A non-consuming lookup let a single disclosed token enroll unlimited keys
    # into the target org.
    case Accounts.consume_invitation_for_enrolment(token) do
      {:ok, %{org: %{id: org_id}, mission_workspace_id: mws_id}} ->
        {:ok, %{org_id: org_id, mission_workspace_id: mws_id}}

      _ ->
        {:error, :invalid_invite}
    end
  end

  defp ensure_fingerprint_unused(%{workspace_id: ws, fingerprint: fp}) do
    # DB-level check: if a key with this fingerprint exists and belongs to a
    # DIFFERENT workspace, reject. Same-workspace match is OK (re-enrollment).
    case Repo.get_by(Key, fingerprint: fp) do
      nil -> :ok
      %Key{workspace_id: ^ws} -> :ok
      %Key{} -> {:error, :fingerprint_conflict}
    end
  end

  # Pre-check before consuming a single-use invite so doomed registrations
  # (revoked workspace or unauthorized key replacement) never burn an invite.
  defp ensure_workspace_enrollable(%{workspace_id: ws, fingerprint: fp}) do
    case Repo.get_by(Key, workspace_id: ws) do
      nil -> :ok
      %Key{revoked_at: %DateTime{}} -> {:error, :revoked}
      %Key{fingerprint: ^fp} -> :ok
      %Key{} -> {:error, :key_mismatch}
    end
  end

  defp enroll(verified, %{org_id: org_id, mission_workspace_id: mws_id}) do
    existing = Repo.get_by(Key, workspace_id: verified.workspace_id)
    status = if existing, do: :ok, else: :created

    case KeyRegistry.enroll(%{
           workspace_id: verified.workspace_id,
           public_key: verified.public_key,
           algorithm: verified.algorithm,
           fingerprint: verified.fingerprint,
           name: verified.name,
           org_id: org_id,
           mission_workspace_id: mws_id
         }) do
      {:ok, key} -> {:ok, key, status}
      {:error, :revoked} -> {:error, :revoked}
      {:error, cs} -> {:error, cs}
    end
  end

  defp summary(%Key{} = key) do
    %{
      workspace_id: key.workspace_id,
      fingerprint: key.fingerprint,
      algorithm: key.algorithm,
      name: key.name,
      org_id: key.org_id,
      mission_workspace_id: key.mission_workspace_id,
      enrolled_at: key.inserted_at,
      last_seen_at: key.last_seen_at
    }
  end

  defp bad_request(conn, reason) when is_atom(reason),
    do: bad_request(conn, Atom.to_string(reason))

  defp bad_request(conn, reason) when is_binary(reason) do
    conn |> put_status(:bad_request) |> json(%{error: reason})
  end

  defp unauthorized(conn, reason) do
    conn |> put_status(:unauthorized) |> json(%{error: reason})
  end

  defp conflict(conn, reason) do
    conn |> put_status(:conflict) |> json(%{error: reason})
  end

  defp format_changeset(%Ecto.Changeset{errors: errors}) do
    Enum.map(errors, fn {field, {message, _opts}} -> "#{field}: #{message}" end)
  end
end
