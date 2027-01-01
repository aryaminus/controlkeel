defmodule ControlKeel.MCP.DiscoveryTest do
  use ExUnit.Case, async: true

  alias ControlKeel.MCP.Discovery

  test "stdio discovery returns actionable unsupported error, not generic transport failure" do
    assert {:error, {:stdio_discovery_unsupported, msg}} =
             Discovery.discover("stdio:///tmp/example", transport: :stdio)

    assert is_binary(msg)
    assert String.contains?(msg, "configured MCP clients")
  end

  test "auto-detected stdio path gets the same actionable error" do
    assert {:error, {:stdio_discovery_unsupported, _msg}} =
             Discovery.discover("/some/local/path")
  end

  test "http discovery blocks loopback targets by default" do
    assert {:error, {:blocked_target, "localhost"}} =
             Discovery.discover("http://localhost:4000/mcp", transport: :http)
  end

  test "http discovery checks the address a host stands for, not its spelling" do
    for host <- ["2130706433", "127.1", "0x7f000001", "100.64.0.1", "[::ffff:127.0.0.1]"] do
      assert {:error, {reason, _host}} =
               Discovery.discover("http://#{host}:4000/mcp", transport: :http)

      assert reason in [:blocked_target, :unresolved_host]
    end
  end
end
