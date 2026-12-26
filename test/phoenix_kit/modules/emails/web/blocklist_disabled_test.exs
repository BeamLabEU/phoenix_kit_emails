defmodule PhoenixKit.Modules.Emails.Web.BlocklistDisabledTest do
  @moduledoc """
  The blocklist keeps applying to outgoing mail while the Emails module is
  off (core calls `RateLimiter.check_blocklist/1` on every send), but its page
  needs the module. The page's refusal used to read just "Email is not
  enabled", as if the list were inactive too.
  """
  use PhoenixKitEmails.DataCase, async: false

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.RateLimiter
  alias PhoenixKit.Modules.Emails.Web.Blocklist

  test "with the module off a blocked address stays blocked and the page says so" do
    {:ok, _} = Emails.enable_system()
    {:ok, _} = RateLimiter.add_to_blocklist("bounced@example.com", "hard_bounce")
    {:ok, _} = Emails.disable_system()
    refute Emails.enabled?()

    assert RateLimiter.check_blocklist("bounced@example.com") == {:blocked, :blocklist}

    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
    {:ok, socket} = Blocklist.mount(%{}, %{}, socket)

    assert socket.assigns.flash["error"] =~ "still applies to outgoing mail"
  end
end
