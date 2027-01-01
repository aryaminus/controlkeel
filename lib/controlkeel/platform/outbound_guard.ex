defmodule ControlKeel.Platform.OutboundGuard do
  @moduledoc """
  Keeps customer-chosen URLs on a shared server away from its private network.

  The host is resolved once and the request goes to that address, so a name can't
  pass the check and then point somewhere else. Redirects are off for the same
  reason. Local mode is unrestricted, and so is a server that sets
  `CONTROLKEEL_WEBHOOK_ALLOW_PRIVATE=true`.
  """

  import Bitwise

  @doc "Req options that send to `url`, or `{:error, reason}` if it isn't allowed."
  def request_options(url, resolver \\ &resolve/1) do
    if ControlKeel.Runtime.local?() or
         Application.get_env(:controlkeel, :webhook_allow_private, false) do
      {:ok, [url: url]}
    else
      public_request_options(url, resolver)
    end
  end

  @doc "Like `request_options/2`, but refuses private addresses in every mode."
  def public_request_options(url, resolver \\ &resolve/1) do
    with %URI{scheme: scheme, host: host} = uri
         when scheme in ["http", "https"] and is_binary(host) and host != "" <- URI.parse(url),
         [address | _] = addresses <- resolver.(host),
         true <- Enum.all?(addresses, &public?/1) do
      {:ok,
       [
         url: %{uri | host: address |> :inet.ntoa() |> to_string()},
         connect_options: [hostname: host],
         redirect: false
       ]}
    else
      [] -> {:error, :unresolved_host}
      _ -> {:error, :private_address}
    end
  end

  defp resolve(host) do
    name = String.to_charlist(host)

    Enum.flat_map([:inet, :inet6], fn family ->
      case :inet.getaddrs(name, family) do
        {:ok, addresses} -> addresses
        {:error, _reason} -> []
      end
    end)
  end

  @doc "Whether an address is on the public internet."
  def public?({a, b, c, _d}) do
    not (a in [0, 10, 127] or a >= 224 or
           (a == 100 and b in 64..127) or
           (a == 169 and b == 254) or
           (a == 172 and b in 16..31) or
           (a == 192 and b == 168) or
           (a == 192 and b == 0 and c in [0, 2]) or
           (a == 198 and b in 18..19))
  end

  # IPv4 addresses written as IPv6 follow the IPv4 rules.
  def public?({0, 0, 0, 0, 0, 0xFFFF, high, low}), do: public?(ipv4(high, low))
  def public?({0x64, 0xFF9B, 0, 0, 0, 0, high, low}), do: public?(ipv4(high, low))
  # Only 2000::/3 is assigned for public use.
  def public?({0x2002, high, low, _, _, _, _, _}), do: public?(ipv4(high, low))
  def public?({first, _, _, _, _, _, _, _}), do: first in 0x2000..0x3FFF

  defp ipv4(high, low), do: {high >>> 8, high &&& 0xFF, low >>> 8, low &&& 0xFF}
end
