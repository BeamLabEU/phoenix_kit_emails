defmodule PhoenixKit.Modules.Emails.InterceptorSamplingTest do
  @moduledoc """
  Which mail the sampling rate applies to. Every sender containing
  "noreply", "system", "admin" or "alert" used to count as system mail and be
  logged whatever the rate, which covers the default `noreply@` sender, so a
  10% rate logged everything.
  """
  use PhoenixKitEmails.DataCase, async: false

  import Swoosh.Email

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Interceptor

  setup do
    {:ok, _} = Emails.enable_system()
    {:ok, _} = Emails.set_sampling_rate(0)
    :ok
  end

  defp mail(from, subject) do
    new() |> to("someone@example.com") |> from(from) |> subject(subject) |> text_body("x")
  end

  test "the sender address no longer exempts mail from the rate" do
    for from <- [
          "noreply@example.com",
          "no-reply@example.com",
          "system@example.com",
          "admin@example.com",
          "alerts@example.com"
        ] do
      refute Interceptor.should_log_email?(mail(from, "Your weekly summary"), []), from
    end
  end

  test "account mail is always logged" do
    email = mail("noreply@example.com", "Confirm your account")

    assert Interceptor.should_log_email?(email, campaign_id: "authentication")
    assert Interceptor.should_log_email?(email, campaign_id: "password_recovery")
    assert Interceptor.should_log_email?(email, category: "system")
    refute Interceptor.should_log_email?(email, campaign_id: "newsletter")
  end

  test "error and alert subjects are always logged" do
    assert Interceptor.should_log_email?(mail("app@example.com", "Payment failure"), [])
    assert Interceptor.should_log_email?(mail("app@example.com", "Security alert"), [])
  end

  test "at 100% everything is logged" do
    {:ok, _} = Emails.set_sampling_rate(100)
    assert Interceptor.should_log_email?(mail("app@example.com", "Hello"), [])
  end
end
