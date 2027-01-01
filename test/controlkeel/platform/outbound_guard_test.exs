defmodule ControlKeel.Platform.OutboundGuardTest do
  use ExUnit.Case, async: false

  alias ControlKeel.Platform.OutboundGuard

  setup do
    previous = Application.get_env(:controlkeel, :runtime_mode)
    Application.put_env(:controlkeel, :runtime_mode, :cloud)
    on_exit(fn -> Application.put_env(:controlkeel, :runtime_mode, previous || :local) end)
  end

  test "a shared server refuses private addresses, including by name" do
    for address <- [
          {127, 0, 0, 1},
          {10, 1, 2, 3},
          {169, 254, 169, 254},
          {100, 64, 0, 1},
          {0, 0, 0, 0, 0, 0, 0, 1},
          {0xFDAA, 0, 0, 0, 0, 0, 0, 3},
          {0xFE80, 0, 0, 0, 0, 0, 0, 1},
          {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}
        ] do
      assert OutboundGuard.request_options("https://hooks.example/x", fn _ -> [address] end) ==
               {:error, :private_address}
    end

    mixed = fn _ -> [{93, 184, 216, 34}, {10, 0, 0, 1}] end

    assert OutboundGuard.request_options("https://hooks.example", mixed) ==
             {:error, :private_address}

    assert OutboundGuard.request_options("https://nope.example", fn _ -> [] end) ==
             {:error, :unresolved_host}

    # The real resolver handles literal addresses.
    assert {:error, :private_address} = OutboundGuard.request_options("http://127.0.0.1:4000/x")
    assert {:error, :private_address} = OutboundGuard.request_options("http://[::1]:4000/x")
  end

  test "a public host is contacted at the address that was checked" do
    resolver = fn "hooks.example" -> [{93, 184, 216, 34}] end

    assert {:ok, options} = OutboundGuard.request_options("https://hooks.example/a?b=1", resolver)
    assert to_string(options[:url]) == "https://93.184.216.34/a?b=1"
    assert options[:connect_options] == [hostname: "hooks.example"]
    assert options[:redirect] == false
  end

  test "local mode is unrestricted" do
    Application.put_env(:controlkeel, :runtime_mode, :local)

    assert OutboundGuard.request_options("http://localhost:9/x") ==
             {:ok, [url: "http://localhost:9/x"]}
  end
end
