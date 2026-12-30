defmodule ControlKeel.Budget.Pricing do
  @moduledoc """
  Token pricing catalog and cost estimation with anti-staleness fallbacks.

  Lookup precedence:
  1. Runtime overrides (`Application.get_env(:controlkeel, :pricing_overrides)` or
     optional JSON file at `CONTROLKEEL_PRICING_FILE`).
  2. Exact match (or alias) in the built-in catalog.
  3. Snapshot-stripped / version-normalized match (e.g. `claude-sonnet-4-6-20260514`
     -> `claude-sonnet-4.6`, `gpt-5.4-2026-08-01` -> `gpt-5.4`).
  4. Local/Ollama `$0` zero-config fallback (`provider in ["ollama", "local"]`).
  5. Provider model-family fallback (e.g. future `claude-sonnet-*`, `gpt-5*-mini*`,
     `gemini-*-flash*`) so newly released model versions do not break budgets.
  """

  @catalog_updated_at ~D[2026-12-29]
  @default_stale_days 180

  # All rates are in cents per 1,000,000 tokens (floats supported, e.g. 7.5 = $0.075/1M).
  @models %{
    # Anthropic Claude
    {"anthropic", "claude-opus-5.6"} => %{input: 400, cached_input: 20, output: 2000},
    {"anthropic", "claude-opus-5.5"} => %{input: 400, cached_input: 20, output: 2000},
    {"anthropic", "claude-sonnet-5.6"} => %{input: 200, cached_input: 10, output: 1000},
    {"anthropic", "claude-sonnet-5.5"} => %{input: 200, cached_input: 10, output: 1000},
    {"anthropic", "claude-haiku-5.5"} => %{input: 10, cached_input: 1, output: 50},
    {"anthropic", "claude-opus-4.8"} => %{input: 500, cached_input: 50, output: 2500},
    {"anthropic", "claude-opus-4.6"} => %{input: 500, cached_input: 50, output: 2500},
    {"anthropic", "claude-opus-4.5"} => %{input: 500, cached_input: 50, output: 2500},
    {"anthropic", "claude-sonnet-4.6"} => %{input: 300, cached_input: 30, output: 1500},
    {"anthropic", "claude-sonnet-4.5"} => %{input: 300, cached_input: 30, output: 1500},
    {"anthropic", "claude-haiku-4.5"} => %{input: 100, cached_input: 10, output: 500},
    {"anthropic", "claude-haiku-4-5-20251001"} => %{input: 100, cached_input: 10, output: 500},
    # OpenAI
    {"openai", "gpt-5.5-pro"} => %{input: 500, cached_input: 50, output: 3000},
    {"openai", "gpt-5.4"} => %{input: 250, cached_input: 25, output: 1500},
    {"openai", "gpt-5.4-mini"} => %{input: 75, cached_input: 7.5, output: 450},
    {"openai", "gpt-5.4-nano"} => %{input: 20, cached_input: 2, output: 125},
    {"openai", "gpt-5"} => %{input: 125, cached_input: 13, output: 1000},
    {"openai", "gpt-5-codex"} => %{input: 125, cached_input: 13, output: 1000},
    {"openai", "gpt-5-mini"} => %{input: 25, cached_input: 3, output: 200},
    {"openai", "gpt-4.1"} => %{input: 200, cached_input: 50, output: 800},
    {"openai", "gpt-4.1-mini"} => %{input: 40, cached_input: 10, output: 160},
    {"openai", "gpt-4o-mini"} => %{input: 15, cached_input: 8, output: 60},
    {"openai", "o3"} => %{input: 200, cached_input: 50, output: 800},
    {"openai", "o4-mini"} => %{input: 110, cached_input: 28, output: 440},
    # Google Gemini
    {"google", "gemini-3.5-pro"} => %{input: 200, cached_input: 20, output: 1200},
    {"google", "gemini-3-pro"} => %{input: 200, cached_input: 20, output: 1200},
    {"google", "gemini-3.5-flash"} => %{input: 50, cached_input: 5, output: 300},
    {"google", "gemini-3-flash"} => %{input: 50, cached_input: 5, output: 300},
    {"google", "gemini-3-flash-lite"} => %{input: 10, cached_input: 1, output: 40},
    {"google", "gemini-2.5-pro"} => %{input: 125, cached_input: 13, output: 1000},
    {"google", "gemini-2.5-flash"} => %{input: 30, cached_input: 3, output: 250},
    {"google", "gemini-2.5-flash-lite"} => %{input: 10, cached_input: 1, output: 40},
    # DeepSeek
    {"deepseek", "deepseek-chat"} => %{input: 27, cached_input: 7, output: 110},
    {"deepseek", "deepseek-reasoner"} => %{input: 55, cached_input: 14, output: 219},
    # Local / Ollama ($0)
    {"ollama", "gemma4:e2b"} => %{input: 0, cached_input: 0, output: 0},
    {"ollama", "gemma4:e4b"} => %{input: 0, cached_input: 0, output: 0},
    {"ollama", "gemma4:12b"} => %{input: 0, cached_input: 0, output: 0},
    {"ollama", "gemma4:26b"} => %{input: 0, cached_input: 0, output: 0},
    {"ollama", "gemma4:31b"} => %{input: 0, cached_input: 0, output: 0},
    {"local", "llama-3.3-70b"} => %{input: 0, cached_input: 0, output: 0},
    {"local", "deepseek-v4-flash"} => %{input: 0, cached_input: 0, output: 0}
  }

  @aliases %{
    {"anthropic", "claude sonnet 4.6"} => {"anthropic", "claude-sonnet-4.6"},
    {"anthropic", "claude opus 4.8"} => {"anthropic", "claude-opus-4.8"},
    {"anthropic", "claude opus 4.6"} => {"anthropic", "claude-opus-4.6"},
    {"anthropic", "claude haiku 4.5"} => {"anthropic", "claude-haiku-4.5"},
    {"anthropic", "claude sonnet 5.6"} => {"anthropic", "claude-sonnet-5.6"},
    {"anthropic", "claude opus 5.6"} => {"anthropic", "claude-opus-5.6"},
    {"google", "gemini 2.5 pro"} => {"google", "gemini-2.5-pro"},
    {"google", "gemini 2.5 flash"} => {"google", "gemini-2.5-flash"},
    {"google", "gemini 3 pro"} => {"google", "gemini-3-pro"},
    {"google", "gemini 3 flash"} => {"google", "gemini-3-flash"}
  }

  @zero_rate %{input: 0, cached_input: 0, output: 0}

  def catalog_updated_at, do: @catalog_updated_at

  def catalog_stale?(today \\ Date.utc_today(), max_age_days \\ @default_stale_days) do
    Date.diff(today, @catalog_updated_at) > max_age_days
  end

  def model_pricing(provider, model), do: fetch_model(provider, model)

  def estimate_cost_cents(provider, model, counts) when is_map(counts) do
    case fetch_model(provider, model) do
      {:ok, pricing} ->
        input_tokens = Map.get(counts, :input_tokens, 0) || 0
        cached_input_tokens = Map.get(counts, :cached_input_tokens, 0) || 0
        output_tokens = Map.get(counts, :output_tokens, 0) || 0

        total_cents =
          per_million_cost(input_tokens, pricing.input) +
            per_million_cost(cached_input_tokens, pricing.cached_input) +
            per_million_cost(output_tokens, pricing.output)

        {:ok, total_cents}

      {:error, :unknown_model} ->
        {:error, :unknown_model}
    end
  end

  def supported_models do
    merged = Map.merge(@models, runtime_overrides())

    Enum.map(merged, fn {{provider, model}, pricing} ->
      %{"provider" => provider, "model" => model, "pricing" => pricing}
    end)
  end

  def fallback_estimate_cents(counts) when is_map(counts) do
    max_input =
      Enum.max_by(@models, fn {_key, pricing} -> pricing.input end)
      |> elem(1)
      |> Map.fetch!(:input)

    max_cached =
      Enum.max_by(@models, fn {_key, pricing} -> pricing.cached_input end)
      |> elem(1)
      |> Map.fetch!(:cached_input)

    max_output =
      Enum.max_by(@models, fn {_key, pricing} -> pricing.output end)
      |> elem(1)
      |> Map.fetch!(:output)

    input_tokens = Map.get(counts, :input_tokens, 0) || 0
    cached_input_tokens = Map.get(counts, :cached_input_tokens, 0) || 0
    output_tokens = Map.get(counts, :output_tokens, 0) || 0

    per_million_cost(input_tokens, max_input) +
      per_million_cost(cached_input_tokens, max_cached) +
      per_million_cost(output_tokens, max_output)
  end

  defp fetch_model(provider, model) do
    provider = normalize(provider)
    model = normalize(model)

    cond do
      provider == "" or model == "" ->
        {:error, :unknown_model}

      true ->
        overrides = runtime_overrides()
        catalog = Map.merge(@models, overrides)

        with :error <- fetch_exact_or_alias(catalog, provider, model),
             :error <- fetch_normalized_variant(catalog, provider, model),
             :error <- fetch_local_or_family_fallback(catalog, provider, model) do
          {:error, :unknown_model}
        end
    end
  end

  defp fetch_exact_or_alias(catalog, provider, model) do
    case Map.fetch(catalog, {provider, model}) do
      {:ok, _} = hit ->
        hit

      :error ->
        case Map.get(@aliases, {provider, model}) do
          nil -> :error
          canonical -> Map.fetch(catalog, canonical)
        end
    end
  end

  defp fetch_normalized_variant(catalog, provider, model) do
    stripped = strip_snapshot_suffix(model)
    dotted = normalize_version_dots(stripped)

    Enum.find_value([stripped, dotted], :error, fn candidate ->
      if candidate != model do
        case fetch_exact_or_alias(catalog, provider, candidate) do
          {:ok, pricing} -> {:ok, pricing}
          :error -> nil
        end
      end
    end)
  end

  defp fetch_local_or_family_fallback(_catalog, provider, _model)
       when provider in ["ollama", "local"] do
    {:ok, @zero_rate}
  end

  defp fetch_local_or_family_fallback(catalog, "anthropic", model) do
    cond do
      String.starts_with?(model, "claude-opus-") ->
        Map.fetch(catalog, {"anthropic", "claude-opus-4.6"})

      String.starts_with?(model, "claude-sonnet-") ->
        Map.fetch(catalog, {"anthropic", "claude-sonnet-4.6"})

      String.starts_with?(model, "claude-haiku-") ->
        Map.fetch(catalog, {"anthropic", "claude-haiku-4.5"})

      true ->
        :error
    end
  end

  defp fetch_local_or_family_fallback(catalog, "openai", model) do
    cond do
      String.starts_with?(model, "gpt-5") and String.contains?(model, "nano") ->
        Map.fetch(catalog, {"openai", "gpt-5.4-nano"})

      String.starts_with?(model, "gpt-5") and String.contains?(model, "mini") ->
        Map.fetch(catalog, {"openai", "gpt-5.4-mini"})

      String.starts_with?(model, "gpt-5") and String.contains?(model, "pro") ->
        Map.fetch(catalog, {"openai", "gpt-5.5-pro"})

      String.starts_with?(model, "gpt-5") ->
        Map.fetch(catalog, {"openai", "gpt-5.4"})

      String.starts_with?(model, "o4-mini") ->
        Map.fetch(catalog, {"openai", "o4-mini"})

      String.starts_with?(model, "o3") ->
        Map.fetch(catalog, {"openai", "o3"})

      true ->
        :error
    end
  end

  defp fetch_local_or_family_fallback(catalog, "google", model) do
    cond do
      String.starts_with?(model, "gemini-") and String.contains?(model, "flash-lite") ->
        Map.fetch(catalog, {"google", "gemini-3-flash-lite"})

      String.starts_with?(model, "gemini-") and String.contains?(model, "flash") ->
        Map.fetch(catalog, {"google", "gemini-3-flash"})

      String.starts_with?(model, "gemini-") and String.contains?(model, "pro") ->
        Map.fetch(catalog, {"google", "gemini-3-pro"})

      true ->
        :error
    end
  end

  defp fetch_local_or_family_fallback(catalog, "deepseek", model) do
    cond do
      String.starts_with?(model, "deepseek-reasoner") or String.starts_with?(model, "deepseek-r") ->
        Map.fetch(catalog, {"deepseek", "deepseek-reasoner"})

      String.starts_with?(model, "deepseek-") ->
        Map.fetch(catalog, {"deepseek", "deepseek-chat"})

      true ->
        :error
    end
  end

  defp fetch_local_or_family_fallback(_catalog, _provider, _model), do: :error

  defp strip_snapshot_suffix(model) do
    model
    |> String.replace(~r/-(?:20\d{2}-?\d{2}-?\d{2}|preview(?:-[a-z0-9-]+)?|latest)$/, "")
    |> String.replace(~r/:latest$/, "")
  end

  # Converts hyphenated major-minor versions like `claude-sonnet-4-6` -> `claude-sonnet-4.6`.
  defp normalize_version_dots(model) do
    String.replace(model, ~r/-(\d+)-(\d+)$/, "-\\1.\\2")
  end

  defp runtime_overrides do
    env_overrides = load_override_file(System.get_env("CONTROLKEEL_PRICING_FILE"))
    app_overrides = normalize_override_map(Application.get_env(:controlkeel, :pricing_overrides))
    Map.merge(env_overrides, app_overrides)
  end

  defp load_override_file(nil), do: %{}
  defp load_override_file(""), do: %{}

  defp load_override_file(path) when is_binary(path) do
    case File.read(path) do
      {:ok, raw} ->
        case Jason.decode(raw) do
          {:ok, decoded} when is_map(decoded) -> normalize_override_map(decoded)
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  defp normalize_override_map(overrides) when is_map(overrides) do
    Enum.reduce(overrides, %{}, fn
      {{provider, model}, rates}, acc when is_binary(provider) and is_binary(model) ->
        case normalize_rates(rates) do
          {:ok, normalized} -> Map.put(acc, {normalize(provider), normalize(model)}, normalized)
          :error -> acc
        end

      {key, rates}, acc when is_binary(key) ->
        case String.split(key, "/", parts: 2) do
          [provider, model] ->
            case normalize_rates(rates) do
              {:ok, normalized} ->
                Map.put(acc, {normalize(provider), normalize(model)}, normalized)

              :error ->
                acc
            end

          _ ->
            acc
        end

      _, acc ->
        acc
    end)
  end

  defp normalize_override_map(_), do: %{}

  defp normalize_rates(rates) when is_map(rates) do
    input = rates[:input] || rates["input"]
    output = rates[:output] || rates["output"]
    cached = rates[:cached_input] || rates["cached_input"] || 0

    if is_number(input) and input >= 0 and is_number(output) and output >= 0 and
         is_number(cached) and cached >= 0 do
      {:ok, %{input: input, cached_input: cached, output: output}}
    else
      :error
    end
  end

  defp normalize_rates(_), do: :error

  defp per_million_cost(0, _rate), do: 0

  defp per_million_cost(tokens, rate_cents_per_million) do
    Float.ceil(tokens * rate_cents_per_million / 1_000_000)
    |> trunc()
  end

  defp normalize(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
  end

  defp normalize(_), do: ""
end
