defmodule ControlKeel.UserConfig.Error do
  @moduledoc "A user's config file could not be read or understood."
  defexception [:message]
end
