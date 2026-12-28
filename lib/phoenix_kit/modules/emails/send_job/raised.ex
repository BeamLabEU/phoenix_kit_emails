defmodule PhoenixKit.Modules.Emails.SendJob.Raised do
  @moduledoc """
  What `SendJob` raises in place of an exception from a send: the original's
  name, so Oban records no more than that.
  """
  defexception [:message]
end
