defmodule ControlKeel.Budget.PricingTest do
  use ExUnit.Case, async: false

  alias ControlKeel.Budget.Pricing

  setup do
    prev_overrides = Application.get_env(:controlkeel, :pricing_overrides)
    prev_file = System.get_env("CONTROLKEEL_PRICING_FILE")

    on_exit(fn ->
      if prev_overrides == nil do
        Application.delete_env(:controlkeel, :pricing_overrides)
      else
        Application.put_env(:controlkeel, :pricing_overrides, prev_overrides)
      end

      if prev_file == nil do
        System.delete_env("CONTROLKEEL_PRICING_FILE")
      else
        System.put_env("CONTROLKEEL_PRICING_FILE", prev_file)
      end
    end)

    :ok
  end

  test "prices current frontier models accurately (GPT-5.4, GPT-5.4-mini, Claude, Gemini, Gemma 4)" do
    assert {:ok, 1750} =
             Pricing.estimate_cost_cents("openai", "gpt-5.4", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    assert {:ok, 533} =
             Pricing.estimate_cost_cents("openai", "gpt-5.4-mini", %{
               input_tokens: 1_000_000,
               cached_input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    assert {:ok, 1800} =
             Pricing.estimate_cost_cents("anthropic", "claude-sonnet-4.6", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    assert {:ok, 1200} =
             Pricing.estimate_cost_cents("anthropic", "claude-sonnet-5.6", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    assert {:ok, 350} =
             Pricing.estimate_cost_cents("google", "gemini-3-flash", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    assert {:ok, 0} =
             Pricing.estimate_cost_cents("ollama", "gemma4:e4b", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })
  end

  test "normalizes dated snapshots and hyphenated version separators" do
    assert {:ok, 1800} =
             Pricing.estimate_cost_cents("anthropic", "claude-sonnet-4-6-20260514", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    assert {:ok, 1750} =
             Pricing.estimate_cost_cents("openai", "gpt-5.4-2026-08-01", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    assert {:ok, 1125} =
             Pricing.estimate_cost_cents("google", "gemini-2.5-pro-preview-06-05", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })
  end

  test "falls back by model family for future snapshots and zero-costs local models" do
    assert {:ok, 3000} =
             Pricing.estimate_cost_cents("anthropic", "claude-opus-9.9", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    assert {:ok, 525} =
             Pricing.estimate_cost_cents("openai", "gpt-5.9-mini", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    assert {:ok, 350} =
             Pricing.estimate_cost_cents("google", "gemini-4-flash", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    assert {:ok, 0} =
             Pricing.estimate_cost_cents("ollama", "custom-future-model:latest", %{
               input_tokens: 500_000,
               output_tokens: 500_000
             })

    assert {:error, :unknown_model} =
             Pricing.estimate_cost_cents("unknown-provider", "mystery-model", %{input_tokens: 100})
  end

  test "supports runtime overrides via app env and CONTROLKEEL_PRICING_FILE" do
    Application.put_env(:controlkeel, :pricing_overrides, %{
      {"openai", "gpt-5.4"} => %{input: 100, cached_input: 10, output: 500},
      {"openai", "gpt-5.4-mini"} => %{input: 50, cached_input: 5, output: 200},
      {"google", "gemini 2.5 pro"} => %{input: 99, cached_input: 9, output: 300}
    })

    assert {:ok, 600} =
             Pricing.estimate_cost_cents("openai", "gpt-5.4", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    # Family fallback honors overridden reference model rates
    assert {:ok, 250} =
             Pricing.estimate_cost_cents("openai", "gpt-5.9-mini", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    # Alias-keyed overrides take precedence over built-in alias rewrites
    assert {:ok, 399} =
             Pricing.estimate_cost_cents("google", "gemini 2.5 pro", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })

    Application.delete_env(:controlkeel, :pricing_overrides)

    path = Path.join(System.tmp_dir!(), "ck-pricing-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)

    File.write!(
      path,
      Jason.encode!(%{"acme/custom-1" => %{"input" => 50, "cached_input" => 5, "output" => 200}})
    )

    System.put_env("CONTROLKEEL_PRICING_FILE", path)

    assert {:ok, 250} =
             Pricing.estimate_cost_cents("acme", "custom-1", %{
               input_tokens: 1_000_000,
               output_tokens: 1_000_000
             })
  end

  test "exposes catalog freshness metadata" do
    assert %Date{} = Pricing.catalog_updated_at()
    refute Pricing.catalog_stale?(Pricing.catalog_updated_at())
    assert Pricing.catalog_stale?(Date.add(Pricing.catalog_updated_at(), 200))
  end
end
