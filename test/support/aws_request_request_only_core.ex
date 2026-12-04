defmodule PhoenixKit.Modules.Emails.Test.RequestOnlyCore do
  @moduledoc """
  Stands in for a core with a `request/2` and no `config/2`: it must not be used.
  """

  def request(_operation, _opts), do: {:error, :request_was_called}
end
