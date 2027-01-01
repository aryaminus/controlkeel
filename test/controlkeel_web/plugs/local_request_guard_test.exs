defmodule ControlKeelWeb.Plugs.LocalRequestGuardTest do
  use ControlKeelWeb.ConnCase

  setup do
    saved = Map.new(~w(CONTROLKEEL_RUNTIME_MODE PHX_HOST), &{&1, System.get_env(&1)})
    Enum.each(saved, fn {name, _} -> System.delete_env(name) end)

    on_exit(fn ->
      Enum.each(saved, fn {name, value} ->
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end)
    end)
  end

  defp request(method, url, headers \\ []) do
    conn =
      Enum.reduce(headers, Plug.Test.conn(method, url), fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)

    @endpoint.call(conn, @endpoint.init([]))
  end

  test "answers loopback names and refuses any other host" do
    for host <- ["localhost:4000", "127.0.0.1:4000", "[::1]:4000", "LOCALHOST"] do
      assert request(:get, "http://#{host}/api/v1/domains").status == 200
    end

    for host <- ["evil.example", "127.0.0.1.evil.example", "0.0.0.0:4000", "192.168.1.5:4000"] do
      assert request(:get, "http://#{host}/api/v1/domains").status == 403
    end
  end

  test "sockets are covered too" do
    assert request(:get, "http://evil.example/live/longpoll?vsn=2.0.0").status == 403

    assert request(:get, "http://localhost:4000/proxy/openai/none/v1/realtime", [
             {"upgrade", "websocket"},
             {"origin", "https://evil.example"}
           ]).status == 403
  end

  test "refuses a foreign origin on writes, and lets tools without one through" do
    url = "http://localhost:4000/api/v1/validate"

    assert request(:post, url).status == 200
    assert request(:post, url, [{"origin", "http://localhost:4000"}]).status == 200

    for origin <- ["https://evil.example", "http://localhost:3000", "null"] do
      assert request(:post, url, [{"origin", origin}]).status == 403
    end

    # Links from other sites still open pages.
    assert request(:get, "http://localhost:4000/api/v1/domains", [
             {"origin", "https://evil.example"}
           ]).status == 200
  end

  test "the configured host works, including behind an HTTPS proxy" do
    System.put_env("PHX_HOST", "ck.example.test")

    assert request(:post, "http://ck.example.test/api/v1/validate", [
             {"origin", "https://ck.example.test"}
           ]).status == 200
  end

  test "hosted modes are not checked" do
    System.put_env("CONTROLKEEL_RUNTIME_MODE", "cloud")
    assert request(:get, "http://any.example/api/v1/domains").status == 401
  end
end
