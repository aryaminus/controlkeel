defmodule ControlKeel.Memory.Store.Sqlite do
  @moduledoc false

  import Ecto.Query, warn: false

  alias ControlKeel.Memory.Embeddings
  alias ControlKeel.Memory.{Embedding, Record}
  alias ControlKeel.Repo
  alias Ecto.Adapters.SQL

  @candidate_multiplier 8

  use Agent

  def start_link(_opts) do
    Agent.start_link(fn -> :not_checked end, name: __MODULE__)
  end

  defp check_fts_availability do
    # The FTS probe is SQLite-specific (queries sqlite_master). In cloud mode
    # Repo.active()/0 is CloudRepo (Postgres), where this query would error and
    # spam logs. Short-circuit when the active adapter is not SQLite3; the
    # search path then degrades to fallback_records, which targets the active
    # repo through Ecto and works on Postgres. Matches the adapter check in
    # ControlKeel.Ops.Database.
    if sqlite_active?() do
      case SQL.query(
             Repo.active(),
             "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'memory_records_fts'",
             []
           ) do
        {:ok, %{rows: [[_name]]}} -> true
        _ -> false
      end
    else
      false
    end
  end

  defp sqlite_active? do
    to_string(Repo.__adapter__()) == "Elixir.Ecto.Adapters.SQLite3"
  end

  defp sqlite_fts_available? do
    try do
      case Agent.get(__MODULE__, & &1) do
        :not_checked ->
          result = check_fts_availability()
          Agent.update(__MODULE__, fn _ -> result end)
          result

        cached ->
          cached
      end
    rescue
      ArgumentError -> check_fts_availability()
    end
  end

  def search(query, opts \\ []) do
    strategy = Keyword.get(opts, :retrieval_strategy, :single_vector)
    normalized = normalize_strategy(strategy)

    case normalized do
      :bm25 -> search_bm25(query, opts)
      :single_vector -> search_vector(query, opts)
      _hybrid -> search_hybrid(query, opts)
    end
  end

  defp normalize_strategy(strategy) when is_atom(strategy), do: strategy

  defp normalize_strategy(strategy) when is_binary(strategy) do
    case strategy do
      "bm25" -> :bm25
      "single_vector" -> :single_vector
      "hybrid_bm25_vector" -> :hybrid_bm25_vector
      _ -> :hybrid_bm25_vector
    end
  end

  defp normalize_strategy(_), do: :single_vector

  defp search_bm25(query, opts) do
    top_k = opts[:top_k] || Application.get_env(:controlkeel, :memory_top_k, 5)
    candidate_limit = max(top_k * @candidate_multiplier, 25)
    include_body = Keyword.get(opts, :include_body, false)
    include_metadata = Keyword.get(opts, :include_metadata, false)
    lexical = lexical_hits_with_scores(query, opts, candidate_limit)
    records = load_records(Map.keys(lexical), query, opts, candidate_limit)

    entries =
      records
      |> Enum.map(fn record ->
        lexical_score = Map.get(lexical, record.id, fallback_lexical_score(record))
        workspace_bonus = if(record.workspace_id == opts[:workspace_id], do: 0.75, else: 0.0)
        session_bonus = if(record.session_id == opts[:session_id], do: 0.35, else: 0.0)

        domain_bonus =
          if record.metadata["domain_pack"] &&
               record.metadata["domain_pack"] == opts[:domain_pack] do
            0.2
          else
            0.0
          end

        recency_bonus = recency_bonus(record.inserted_at)
        score = lexical_score + workspace_bonus + session_bonus + domain_bonus + recency_bonus

        base = %{
          id: record.id,
          record_type: record.record_type,
          title: record.title,
          summary: record.summary,
          source_type: record.source_type,
          source_id: record.source_id,
          session_id: record.session_id,
          task_id: record.task_id,
          workspace_id: record.workspace_id,
          inserted_at: record.inserted_at,
          lexical_score: Float.round(lexical_score, 4),
          semantic_score: 0.0,
          score: Float.round(score, 4)
        }

        base
        |> maybe_add_field(:body, record.body, include_body)
        |> maybe_add_field(:tags, record.tags, true)
        |> maybe_add_field(:metadata, record.metadata, include_metadata)
      end)
      |> Enum.sort_by(& &1.score, :desc)
      |> Enum.take(top_k)

    %{
      entries: entries,
      query: query,
      total_count: length(entries),
      semantic_available: false
    }
  end

  defp search_vector(query, opts) do
    top_k = opts[:top_k] || Application.get_env(:controlkeel, :memory_top_k, 5)
    candidate_limit = max(top_k * @candidate_multiplier, 25)
    include_body = Keyword.get(opts, :include_body, false)
    include_metadata = Keyword.get(opts, :include_metadata, false)

    {semantic_available, query_embedding} =
      case Embeddings.embed(query) do
        {:ok, payload} -> {true, payload.embedding}
        _error -> {false, nil}
      end

    records =
      if semantic_available do
        Record
        |> maybe_scope_records(opts)
        |> order_by([r], desc: r.inserted_at)
        |> limit(^candidate_limit)
        |> Repo.all()
      else
        fallback_records(query, opts, candidate_limit)
      end

    embeddings =
      if semantic_available do
        load_embeddings(records)
      else
        %{}
      end

    lexical = %{}

    entries =
      records
      |> Enum.map(
        &score_record(
          &1,
          lexical,
          embeddings,
          query_embedding,
          opts,
          include_body,
          include_metadata
        )
      )
      |> Enum.sort_by(& &1.score, :desc)
      |> Enum.take(top_k)

    %{
      entries: entries,
      query: query,
      total_count: length(entries),
      semantic_available: semantic_available
    }
  end

  defp search_hybrid(query, opts) do
    top_k = opts[:top_k] || Application.get_env(:controlkeel, :memory_top_k, 5)
    candidate_limit = max(top_k * @candidate_multiplier, 25)
    include_body = Keyword.get(opts, :include_body, false)
    include_metadata = Keyword.get(opts, :include_metadata, false)

    lexical = lexical_hits_with_scores(query, opts, candidate_limit)

    {semantic_available, query_embedding} =
      case Embeddings.embed(query) do
        {:ok, payload} -> {true, payload.embedding}
        _error -> {false, nil}
      end

    lexical_ids = Map.keys(lexical)

    vector_records =
      if semantic_available do
        Record
        |> maybe_scope_records(opts)
        |> order_by([r], desc: r.inserted_at)
        |> limit(^candidate_limit)
        |> Repo.all()
      else
        []
      end

    vector_ids = Enum.map(vector_records, & &1.id)
    all_ids = (lexical_ids ++ vector_ids) |> Enum.uniq()

    records =
      if all_ids == [] do
        fallback_records(query, opts, candidate_limit)
      else
        Record
        |> where([r], r.id in ^all_ids)
        |> maybe_scope_records(opts)
        |> Repo.all()
        |> case do
          [] -> fallback_records(query, opts, candidate_limit)
          found -> found
        end
      end

    embeddings =
      if semantic_available do
        load_embeddings(records)
      else
        %{}
      end

    semantic_scores =
      if semantic_available and query_embedding do
        Enum.into(records, %{}, fn record ->
          {record.id, cosine_similarity(query_embedding, Map.get(embeddings, record.id))}
        end)
      else
        %{}
      end

    # RRF fusion with raw bm25 magnitude: normalize bm25 to 0..1 then RRF
    max_bm25 =
      case Map.values(lexical) do
        [] -> 1.0
        values -> Enum.max(values) |> max(1.0)
      end

    rrf_k = 60

    entries =
      records
      |> Enum.map(fn record ->
        bm25_raw = Map.get(lexical, record.id, 0.0)
        sem_raw = Map.get(semantic_scores, record.id, 0.0)

        # Rank-based RRF: compute rank per signal
        bm25_rank = bm25_rank_for(record.id, lexical)
        sem_rank = semantic_rank_for(record.id, semantic_scores)

        # Use raw magnitude for bm25 component (not 1/rank) per spec
        bm25_magnitude = bm25_raw / max_bm25
        bm25_rrf = if bm25_rank, do: 1.0 / (rrf_k + bm25_rank), else: 0.0
        sem_rrf = if sem_rank, do: 1.0 / (rrf_k + sem_rank), else: 0.0

        # Hybrid: normalize bm25 magnitude + semantic cosine, fused via RRF
        fused = bm25_magnitude * 0.5 + sem_raw * 0.8 + bm25_rrf + sem_rrf

        workspace_bonus = if(record.workspace_id == opts[:workspace_id], do: 0.75, else: 0.0)
        session_bonus = if(record.session_id == opts[:session_id], do: 0.35, else: 0.0)

        domain_bonus =
          if record.metadata["domain_pack"] &&
               record.metadata["domain_pack"] == opts[:domain_pack] do
            0.2
          else
            0.0
          end

        recency_bonus = recency_bonus(record.inserted_at)
        score = fused + workspace_bonus + session_bonus + domain_bonus + recency_bonus

        base = %{
          id: record.id,
          record_type: record.record_type,
          title: record.title,
          summary: record.summary,
          source_type: record.source_type,
          source_id: record.source_id,
          session_id: record.session_id,
          task_id: record.task_id,
          workspace_id: record.workspace_id,
          inserted_at: record.inserted_at,
          lexical_score: Float.round(bm25_raw, 4),
          semantic_score: Float.round(sem_raw, 4),
          score: Float.round(score, 4)
        }

        base
        |> maybe_add_field(:body, record.body, include_body)
        |> maybe_add_field(:tags, record.tags, true)
        |> maybe_add_field(:metadata, record.metadata, include_metadata)
      end)
      |> Enum.sort_by(& &1.score, :desc)
      |> Enum.take(top_k)

    %{
      entries: entries,
      query: query,
      total_count: length(entries),
      semantic_available: semantic_available
    }
  end

  defp bm25_rank_for(id, lexical) do
    sorted =
      lexical
      |> Enum.sort_by(fn {_id, score} -> score end, :desc)
      |> Enum.map(fn {rid, _} -> rid end)

    case Enum.find_index(sorted, &(&1 == id)) do
      nil -> nil
      idx -> idx + 1
    end
  end

  defp semantic_rank_for(id, semantic_scores) do
    sorted =
      semantic_scores
      |> Enum.sort_by(fn {_id, score} -> score end, :desc)
      |> Enum.map(fn {rid, _} -> rid end)

    case Enum.find_index(sorted, &(&1 == id)) do
      nil -> nil
      idx -> idx + 1
    end
  end

  defp lexical_hits_with_scores(query, opts, limit) when is_binary(query) do
    if sqlite_fts_available?() and String.trim(query) != "" do
      match = fts_query(query)

      sql = """
      SELECT mr.id, bm25(memory_records_fts)
      FROM memory_records_fts
      JOIN memory_records mr ON mr.id = memory_records_fts.memory_record_id
      WHERE memory_records_fts MATCH ?
      #{filter_sql(opts)}
      ORDER BY bm25(memory_records_fts), mr.inserted_at DESC
      LIMIT ?
      """

      case SQL.query(Repo.active(), sql, filter_params(match, opts) ++ [limit]) do
        {:ok, %{rows: rows}} ->
          Enum.into(rows, %{}, fn [id, bm25_score] ->
            # bm25 returns negative scores; negate to get positive magnitude
            magnitude =
              case bm25_score do
                nil -> 0.0
                v when is_number(v) -> abs(v)
                _ -> 0.0
              end

            {id, magnitude}
          end)

        _error ->
          %{}
      end
    else
      %{}
    end
  end

  defp load_records([], query, opts, limit), do: fallback_records(query, opts, limit)

  defp load_records(ids, query, opts, limit) do
    records =
      Record
      |> where([r], r.id in ^ids)
      |> maybe_scope_records(opts)
      |> Repo.all()

    if records == [] do
      fallback_records(query, opts, limit)
    else
      records
    end
  end

  defp fallback_records(query, opts, limit) do
    tokens = tokenize_query(query)

    Record
    |> maybe_scope_records(opts)
    |> maybe_apply_token_filter(tokens)
    |> order_by([r], desc: r.inserted_at)
    |> limit(^limit)
    |> Repo.all()
  end

  defp maybe_scope_records(query, opts) do
    query
    |> where([r], is_nil(r.archived_at))
    |> maybe_scope_visibility(opts)
    |> maybe_scope(:session_id, opts[:session_id])
    |> maybe_scope(:task_id, opts[:task_id])
    |> maybe_scope(:record_type, opts[:record_type])
    |> maybe_scope(:source_type, opts[:source_type])
    |> maybe_scope(:source_id, opts[:source_id])
  end

  defp maybe_scope_visibility(query, opts) do
    case {opts[:workspace_id], opts[:org_id], opts[:visibility]} do
      {nil, nil, _} ->
        query

      {workspace_id, nil, _} ->
        from(r in query, where: r.workspace_id == ^workspace_id)

      {workspace_id, org_id, :org} ->
        from(r in query,
          where:
            r.workspace_id == ^workspace_id or
              (r.visibility == "org" and r.shared_org_id == ^org_id) or
              r.visibility == "admin"
        )

      {_workspace_id, org_id, :admin} ->
        from(r in query,
          where:
            r.visibility == "admin" or
              (r.visibility == "org" and r.shared_org_id == ^org_id)
        )

      {workspace_id, _org_id, _} ->
        from(r in query, where: r.workspace_id == ^workspace_id)
    end
  end

  defp maybe_scope(query, _field, nil), do: query

  defp maybe_scope(query, field, value) do
    from(r in query, where: field(r, ^field) == ^value)
  end

  defp maybe_apply_token_filter(query, []), do: query

  defp maybe_apply_token_filter(query, tokens) do
    conditions =
      Enum.reduce(tokens, dynamic(false), fn token, dynamic ->
        pattern = "%" <> String.downcase(token) <> "%"

        dynamic(
          [r],
          ^dynamic or
            like(fragment("lower(?)", r.title), ^pattern) or
            like(fragment("lower(?)", r.summary), ^pattern) or
            like(fragment("lower(?)", r.body), ^pattern)
        )
      end)

    where(query, ^conditions)
  end

  defp load_embeddings(records) do
    ids = Enum.map(records, & &1.id)

    Embedding
    |> where([e], e.memory_record_id in ^ids)
    |> order_by([e], desc: e.inserted_at)
    |> Repo.all()
    |> Enum.group_by(& &1.memory_record_id)
    |> Enum.into(%{}, fn {id, [latest | _rest]} -> {id, latest.embedding} end)
  end

  defp score_record(
         record,
         lexical,
         embeddings,
         query_embedding,
         opts,
         include_body,
         include_metadata
       ) do
    lexical_score = Map.get(lexical, record.id, fallback_lexical_score(record))
    semantic_score = cosine_similarity(query_embedding, Map.get(embeddings, record.id))
    workspace_bonus = if(record.workspace_id == opts[:workspace_id], do: 0.75, else: 0.0)
    session_bonus = if(record.session_id == opts[:session_id], do: 0.35, else: 0.0)

    domain_bonus =
      if record.metadata["domain_pack"] && record.metadata["domain_pack"] == opts[:domain_pack] do
        0.2
      else
        0.0
      end

    recency_bonus = recency_bonus(record.inserted_at)

    score =
      lexical_score + semantic_score * 1.5 + workspace_bonus + session_bonus + domain_bonus +
        recency_bonus

    base = %{
      id: record.id,
      record_type: record.record_type,
      title: record.title,
      summary: record.summary,
      source_type: record.source_type,
      source_id: record.source_id,
      session_id: record.session_id,
      task_id: record.task_id,
      workspace_id: record.workspace_id,
      inserted_at: record.inserted_at,
      lexical_score: Float.round(lexical_score, 4),
      semantic_score: Float.round(semantic_score, 4),
      score: Float.round(score, 4)
    }

    base
    |> maybe_add_field(:body, record.body, include_body)
    |> maybe_add_field(:tags, record.tags, true)
    |> maybe_add_field(:metadata, record.metadata, include_metadata)
  end

  defp maybe_add_field(map, _key, _value, false), do: map
  defp maybe_add_field(map, key, value, true), do: Map.put(map, key, value)

  defp recency_bonus(inserted_at) do
    age_seconds =
      max(DateTime.diff(DateTime.utc_now(), inserted_at || DateTime.utc_now(), :second), 0)

    Float.round(max(0.0, 0.25 - age_seconds / 604_800), 4)
  end

  defp fallback_lexical_score(record) do
    size =
      [record.title, record.summary, record.body]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" ")
      |> byte_size()

    min(size / 500, 0.2)
  end

  defp cosine_similarity(nil, _vector), do: 0.0
  defp cosine_similarity(_vector, nil), do: 0.0

  defp cosine_similarity(left, right) when length(left) == length(right) and left != [] do
    numerator = Enum.zip_with(left, right, &(&1 * &2)) |> Enum.sum()
    left_mag = :math.sqrt(Enum.reduce(left, 0.0, &(&1 * &1 + &2)))
    right_mag = :math.sqrt(Enum.reduce(right, 0.0, &(&1 * &1 + &2)))

    if left_mag == 0.0 or right_mag == 0.0 do
      0.0
    else
      numerator / (left_mag * right_mag)
    end
  end

  defp cosine_similarity(_left, _right), do: 0.0

  defp fts_query(query) do
    query
    |> tokenize_query()
    |> Enum.map(&"#{&1}*")
    |> Enum.join(" OR ")
  end

  defp tokenize_query(query) do
    ~r/[\p{L}\p{N}_-]+/u
    |> Regex.scan(query)
    |> List.flatten()
    |> Enum.uniq()
  end

  defp filter_sql(opts) do
    base =
      case {opts[:workspace_id], opts[:org_id], opts[:visibility]} do
        {workspace_id, org_id, :org} when not is_nil(workspace_id) and not is_nil(org_id) ->
          "(mr.workspace_id = ? OR (mr.visibility = 'org' AND mr.shared_org_id = ?) OR mr.visibility = 'admin')"

        {nil, org_id, :admin} when not is_nil(org_id) ->
          "(mr.visibility = 'admin' OR (mr.visibility = 'org' AND mr.shared_org_id = ?))"

        {workspace_id, _, _} when not is_nil(workspace_id) ->
          "mr.workspace_id = ?"

        _ ->
          nil
      end

    clauses =
      List.wrap(base)
      |> maybe_clause("mr.session_id = ?", opts[:session_id])
      |> maybe_clause("mr.task_id = ?", opts[:task_id])
      |> maybe_clause("mr.record_type = ?", opts[:record_type])
      |> maybe_clause("mr.source_type = ?", opts[:source_type])
      |> maybe_clause("mr.source_id = ?", opts[:source_id])
      |> Kernel.++(["mr.archived_at IS NULL"])

    " AND " <> Enum.join(clauses, " AND ")
  end

  defp filter_params(match, opts) do
    workspace_params =
      case {opts[:workspace_id], opts[:org_id], opts[:visibility]} do
        {workspace_id, org_id, :org} when not is_nil(workspace_id) and not is_nil(org_id) ->
          [workspace_id, org_id]

        {nil, org_id, :admin} when not is_nil(org_id) ->
          [org_id]

        {workspace_id, _, _} when not is_nil(workspace_id) ->
          [workspace_id]

        _ ->
          []
      end

    [match]
    |> Kernel.++(workspace_params)
    |> maybe_param(opts[:session_id])
    |> maybe_param(opts[:task_id])
    |> maybe_param(opts[:record_type])
    |> maybe_param(opts[:source_type])
    |> maybe_param(opts[:source_id])
  end

  defp maybe_clause(clauses, _sql, nil), do: clauses
  defp maybe_clause(clauses, sql, _value), do: clauses ++ [sql]

  defp maybe_param(params, nil), do: params
  defp maybe_param(params, value), do: params ++ [value]
end
