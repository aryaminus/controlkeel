defmodule ControlKeel.Proxy do
  @moduledoc false

  @default_timeout_ms 15_000

  alias ControlKeel.Mission.Session
  alias ControlKeelWeb.Endpoint

  def openai_upstream do
    Application.get_env(:controlkeel, __MODULE__, [])
    |> Keyword.get(:openai_upstream, "https://api.openai.com")
  end

  def anthropic_upstream do
    Application.get_env(:controlkeel, __MODULE__, [])
    |> Keyword.get(:anthropic_upstream, "https://api.anthropic.com")
  end

  def gemini_upstream do
    Application.get_env(:controlkeel, __MODULE__, [])
    |> Keyword.get(:gemini_upstream, "https://generativelanguage.googleapis.com")
  end

  def timeout_ms do
    Application.get_env(:controlkeel, __MODULE__, [])
    |> Keyword.get(:timeout_ms, @default_timeout_ms)
  end

  def semgrep_bin do
    Application.get_env(:controlkeel, __MODULE__, [])
    |> Keyword.get(:semgrep_bin, System.get_env("CONTROLKEEL_SEMGREP_BIN") || "semgrep")
  end

  def aislop_bin do
    Application.get_env(:controlkeel, __MODULE__, [])
    |> Keyword.get(:aislop_bin, System.get_env("CONTROLKEEL_AISLOP_BIN") || "aislop")
  end

  def deepsec_bin do
    Application.get_env(:controlkeel, __MODULE__, [])
    |> Keyword.get(:deepsec_bin, System.get_env("CONTROLKEEL_DEEPSEC_BIN") || "deepsec")
  end

  def url(%Session{proxy_token: proxy_token}, :openai, suffix) when is_binary(suffix) do
    base_url() <> "/proxy/openai/#{proxy_token}" <> suffix
  end

  def url(%Session{proxy_token: proxy_token}, :anthropic, suffix) when is_binary(suffix) do
    base_url() <> "/proxy/anthropic/#{proxy_token}" <> suffix
  end

  def url(%Session{proxy_token: proxy_token}, :gemini, suffix) when is_binary(suffix) do
    base_url() <> "/proxy/gemini/#{proxy_token}" <> suffix
  end

  def realtime_url(%Session{} = session, provider, suffix) do
    session
    |> url(provider, suffix)
    |> String.replace_prefix("http://", "ws://")
    |> String.replace_prefix("https://", "wss://")
  end

  def redacted_url(%Session{}, provider, suffix)
      when provider in [:openai, :anthropic, :gemini] and is_binary(suffix) do
    base_url() <> redacted_path(provider, suffix)
  end

  @doc """
  The proxy path to store or show. The real path holds the session's token, which
  is all a caller needs to use the proxy.
  """
  def redacted_path(provider, suffix), do: "/proxy/#{provider}/[REDACTED]" <> suffix

  def redacted_realtime_url(%Session{} = session, provider, suffix) do
    session
    |> redacted_url(provider, suffix)
    |> String.replace_prefix("http://", "ws://")
    |> String.replace_prefix("https://", "wss://")
  end

  def endpoint_urls(%Session{} = session) do
    %{
      openai_responses: url(session, :openai, "/v1/responses"),
      openai_chat: url(session, :openai, "/v1/chat/completions"),
      openai_completions: url(session, :openai, "/v1/completions"),
      openai_embeddings: url(session, :openai, "/v1/embeddings"),
      openai_models: url(session, :openai, "/v1/models"),
      openai_realtime: realtime_url(session, :openai, "/v1/realtime"),
      anthropic_messages: url(session, :anthropic, "/v1/messages"),
      gemini_chat: url(session, :gemini, "/v1beta/chat/completions"),
      gemini_models: url(session, :gemini, "/v1beta/openai/models")
    }
  end

  def websocket_upstream_url(provider, suffix, query_string \\ nil)

  def websocket_upstream_url(:openai, suffix, query_string) do
    openai_upstream()
    |> String.replace_prefix("http://", "ws://")
    |> String.replace_prefix("https://", "wss://")
    |> Kernel.<>(suffix)
    |> append_query(query_string)
  end

  def websocket_upstream_url(:anthropic, suffix, query_string) do
    anthropic_upstream()
    |> String.replace_prefix("http://", "ws://")
    |> String.replace_prefix("https://", "wss://")
    |> Kernel.<>(suffix)
    |> append_query(query_string)
  end

  def websocket_upstream_url(:gemini, suffix, query_string) do
    gemini_upstream()
    |> String.replace_prefix("http://", "ws://")
    |> String.replace_prefix("https://", "wss://")
    |> Kernel.<>(suffix)
    |> append_query(query_string)
  end

  def base_url do
    Endpoint.url()
  end

  defp append_query(url, nil), do: url
  defp append_query(url, ""), do: url
  defp append_query(url, query_string), do: url <> "?" <> query_string
end
