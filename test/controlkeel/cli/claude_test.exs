defmodule ControlKeel.CLI.ClaudeTest do
  use ExUnit.Case, async: true

  alias ControlKeel.CLI.Claude

  test "claude doesn't inherit the packaged app's own settings" do
    path = "/opt/ck/erts-15/bin:/opt/ck/bin:/opt/ckother/bin:/usr/bin"
    settings = Map.new(Claude.child_settings(path, "/opt/ck"))

    assert settings["PATH"] == "/opt/ckother/bin:/usr/bin"
    assert Map.fetch!(settings, "__BURRITO") == nil
    assert Map.fetch!(settings, "BINDIR") == nil
  end

  test "a source run keeps its PATH" do
    assert {"PATH", "/usr/bin:/bin"} in Claude.child_settings("/usr/bin:/bin", nil)
  end
end
