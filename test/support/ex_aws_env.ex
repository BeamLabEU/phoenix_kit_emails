defmodule PhoenixKitEmails.Test.ExAwsEnv do
  @moduledoc """
  Snapshots `Application.get_all_env(:ex_aws)` and restores it when the test
  ends, so a test may set `:ex_aws` freely. Tests using it must not be `async`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "Restores `:ex_aws` to its current state when the test ends."
  def preserve do
    settings = Application.get_all_env(:ex_aws)

    on_exit(fn ->
      for {key, _value} <- Application.get_all_env(:ex_aws),
          do: Application.delete_env(:ex_aws, key)

      for {key, value} <- settings, do: Application.put_env(:ex_aws, key, value)
    end)
  end
end
