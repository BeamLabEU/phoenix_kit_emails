defmodule PhoenixKit.Modules.Emails.Test.RaisingConfigCore do
  @moduledoc """
  Stands in for a core whose `config/2` fails with something other than an
  `ArgumentError`; that must reach the caller as it is.
  """

  def config(_service, _opts), do: raise("config exploded")
end
