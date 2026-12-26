defmodule PhoenixKit.Modules.Emails.InterceptorExitTest do
  @moduledoc """
  A pool that goes away under a call EXITS rather than raises. Core calls
  `intercept_before_send/2` with nothing around it, so an exit that got out
  would end the send: the email must come back untouched and go out untracked.
  """
  use PhoenixKitEmails.DataCase, async: false

  import ExUnit.CaptureLog
  import Swoosh.Email

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Interceptor
  alias PhoenixKitEmails.Test.Repo

  test "an exit while logging returns the email untouched" do
    {:ok, _} = Emails.enable_system()

    email =
      new()
      |> to("recipient@example.com")
      |> from("sender@example.com")
      |> subject("Hello")
      |> text_body("Hello")

    # The control: with the repo answering, the email is logged and tagged.
    assert %{headers: %{"X-PhoenixKit-Log-Id" => _}} = Interceptor.intercept_before_send(email)

    # The settings reads still answer; the log's insert exits.
    Repo.exit_on(:insert)
    on_exit(fn -> Repo.exit_on(nil) end)
    assert catch_exit(Interceptor.create_email_log(email, [])) == :noproc

    {result, log} = with_log(fn -> Interceptor.intercept_before_send(email) end)
    Repo.exit_on(nil)

    assert result == email
    assert log =~ "exited before send"
  end
end
