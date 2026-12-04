defmodule PhoenixKit.Modules.Emails.Test.OldShapeCore do
  @moduledoc """
  Stands in for a core whose `request` is `request(operation, service, opts \\\\ [])`:
  it exports `request/2` too, but with another meaning (the keyword list would
  land in `service`). Its `config/2` is the one that counts.
  """

  def request(_operation, _service, _opts \\ []), do: {:error, :the_old_shape_request_was_called}

  def config(service, opts), do: ExAws.Config.new(service, opts)
end
