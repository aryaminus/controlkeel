defmodule ControlKeel.Cloud.RateLimiter do
  @moduledoc """
  Per-workspace token-bucket rate limiter for `/cloud/v1` HTTP routes.

  Backed by a single named ETS table. The GenServer is only responsible
  for table ownership at boot; the hot path (`hit/2`) reads and writes
  ETS directly with `write_concurrency: true` for parallel-process throughput.

  ## Algorithm

  Classic token bucket. Each workspace gets a bucket of size `:burst`.
  Tokens refill at `:refill_per_sec`. A request that finds at least 1 token
  consumes it and returns `:ok`. A request that finds < 1 token returns
  `{:error, :rate_limited, retry_after_seconds}`.

  ## Defaults

      burst:           60 requests
      refill_per_sec:   1 token

  Override per environment via:

      config :controlkeel, :cloud_rate_limit, %{burst: 120, refill_per_sec: 2}

  ## Scope

  **Single-node only.** Each Fly machine maintains its own bucket. For
  multi-node coordination, replace the ETS backend with a distributed
  store (NATS KV, Redis). That's a separate slice — out of scope for P3.5.
  """

  use GenServer

  @table :ck_cloud_rate_limiter
  @default_burst 60
  @default_refill_per_sec 1

  @typedoc "Result of a hit attempt."
  @type result :: :ok | {:error, :rate_limited, non_neg_integer()}

  # ── Public API ──────────────────────────────────────────────────────

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Hit the bucket for an arbitrary key (not just a workspace id).

  Same token-bucket semantics as `hit/2`, but accepts any term. Used for
  per-IP throttling on unauthenticated surfaces, per-secret throttling on
  short-lived codes, and other token-consuming flows where there is no
  workspace to key on yet. Callers namespace their keys so they cannot
  collide with workspace buckets.
  """
  @spec hit_key(term(), keyword()) :: result()
  def hit_key(key, opts \\ []) when not is_nil(key) do
    burst = Keyword.get(opts, :burst, configured(:burst, @default_burst))

    refill =
      Keyword.get(opts, :refill_per_sec, configured(:refill_per_sec, @default_refill_per_sec))

    now_ms = System.monotonic_time(:millisecond)
    do_hit(key, burst, refill, now_ms)
  end

  @doc """
  Consume one token for `workspace_id`. Returns `:ok` on success or
  `{:error, :rate_limited, retry_after_seconds}` when the bucket is empty.
  """
  @spec hit(integer(), keyword()) :: result()
  def hit(workspace_id, opts \\ []) when is_integer(workspace_id) do
    burst = Keyword.get(opts, :burst, configured(:burst, @default_burst))

    refill =
      Keyword.get(opts, :refill_per_sec, configured(:refill_per_sec, @default_refill_per_sec))

    now_ms = System.monotonic_time(:millisecond)
    do_hit(workspace_id, burst, refill, now_ms)
  end

  @doc "Reset all buckets. Useful in tests."
  @spec reset() :: :ok
  def reset do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
    end

    :ok
  end

  # ── GenServer ──────────────────────────────────────────────────────

  @max_buckets 10_000
  @max_namespace_buckets 2_500
  @prune_interval_ms 60_000
  @min_idle_ttl_ms 300_000

  @impl true
  def init(_opts) do
    # Idempotent: if the table already exists (e.g. an earlier test crashed
    # the owner but the table survived), reuse it.
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:set, :public, :named_table, write_concurrency: true])

      _existing ->
        :ok
    end

    Process.send_after(self(), :prune_idle, @prune_interval_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:prune_idle, state) do
    prune_idle_buckets(System.monotonic_time(:millisecond))
    Process.send_after(self(), :prune_idle, @prune_interval_ms)
    {:noreply, state}
  end

  defp prune_idle_buckets(now_ms) do
    if :ets.whereis(@table) != :undefined do
      # Support both 4-tuple `{key, tokens, last_ms, expires_at_ms}` and legacy
      # 3-tuple `{key, tokens, last_ms}` rows so upgrades never crash.
      legacy_cutoff = now_ms - @min_idle_ttl_ms

      :ets.select_delete(@table, [
        {{:"$1", :"$2", :"$3", :"$4"}, [{:<, :"$4", now_ms}], [true]},
        {{:"$1", :"$2", :"$3"}, [{:<, :"$3", legacy_cutoff}], [true]}
      ])
    end

    :ok
  end

  # ── Token-bucket math ──────────────────────────────────────────────

  defp do_hit(key, burst, refill, now_ms) do
    ttl_ms = bucket_ttl_ms(burst, refill)

    case :ets.lookup(@table, key) do
      [] ->
        if :ets.info(@table, :size) >= @max_buckets or namespace_full?(key) do
          prune_idle_buckets(now_ms)
        end

        if :ets.info(@table, :size) >= @max_buckets or namespace_full?(key) do
          {:error, :rate_limited, 1}
        else
          # First request from this key: hand out a burst-1 bucket.
          :ets.insert(@table, {key, burst - 1, now_ms, now_ms + ttl_ms})
          :ok
        end

      [entry] ->
        {tokens, last_ms} = extract_tokens_and_last(entry)
        elapsed_s = max(now_ms - last_ms, 0) / 1000
        refilled = min(burst, tokens + elapsed_s * refill)

        if refilled >= 1 do
          :ets.insert(@table, {key, refilled - 1, now_ms, now_ms + ttl_ms})
          :ok
        else
          retry_after = max(ceil_div(1 - refilled, refill), 1)
          {:error, :rate_limited, retry_after}
        end
    end
  end

  defp extract_tokens_and_last({_key, tokens, last_ms, _expires_at}), do: {tokens, last_ms}
  defp extract_tokens_and_last({_key, tokens, last_ms}), do: {tokens, last_ms}

  # Keep a bucket at least until it would fully refill from 0 -> burst, so slow
  # refill surfaces (e.g. device-code lookup at 0.01 tokens/s) cannot reset early.
  defp bucket_ttl_ms(burst, refill) when is_number(refill) and refill > 0 do
    refill_ms = ceil(burst / refill * 1000)
    max(@min_idle_ttl_ms, refill_ms)
  end

  defp bucket_ttl_ms(_burst, _refill), do: @min_idle_ttl_ms

  # Partition capacity by key namespace so attacker-controlled lookup keys on
  # one surface (e.g. {:device_code, ...}) cannot exhaust buckets for unrelated
  # tenants or surfaces.
  defp namespace_full?(key) do
    case key_namespace(key) do
      nil ->
        false

      ns ->
        count =
          :ets.select_count(@table, [
            {{{ns, :_}, :_, :_, :_}, [], [true]},
            {{{ns, :_}, :_, :_}, [], [true]}
          ])

        count >= @max_namespace_buckets
    end
  end

  defp key_namespace({ns, _}) when is_atom(ns) or is_binary(ns), do: ns
  defp key_namespace(_), do: nil

  defp ceil_div(_, 0), do: 1

  defp ceil_div(numer, denom) do
    quot = numer / denom
    if quot == trunc(quot), do: trunc(quot), else: trunc(quot) + 1
  end

  defp configured(key, default) do
    :controlkeel
    |> Application.get_env(:cloud_rate_limit, %{})
    |> Map.get(key, default)
  end
end
