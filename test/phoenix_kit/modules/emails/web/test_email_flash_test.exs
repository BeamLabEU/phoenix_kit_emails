defmodule PhoenixKit.Modules.Emails.Web.TestEmailFlashTest do
  @moduledoc """
  The test-email button must not say "sent" for a send that never happened.

  Core's `deliver_email/2` answers `{:ok, _}` for three things that are not a
  send: the local dev mailbox being off, a recipient nobody can deliver to,
  and a hand-over to the send queue. The handler is driven the way LiveView
  drives it (there is no router in this package), with the provider stubbed —
  the shapes under test are core's documented return contract.
  """

  use PhoenixKitEmails.DataCase, async: false

  alias PhoenixKit.Modules.Emails.Web.Emails, as: EmailsLive

  defmodule SuppressedProvider do
    @moduledoc false
    def send_test_tracking_email(_recipient, _user_uuid),
      do: {:ok, %{id: "dev-mailbox-suppressed", suppressed: true}}
  end

  defmodule UndeliverableProvider do
    @moduledoc false
    def send_test_tracking_email(_recipient, _user_uuid),
      do: {:ok, %{id: "no-deliverable-recipients", suppressed: true}}
  end

  defmodule QueuedProvider do
    @moduledoc false
    def send_test_tracking_email(_recipient, _user_uuid),
      do: {:ok, %{id: "ref-1", queued: true}}
  end

  # put_flash/3 writes through socket.private.live_temp, which a bare socket
  # does not have until the LiveView lifecycle sets it up.
  defp socket do
    %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, flash: %{}},
      private: %{live_temp: %{flash: %{}}}
    }
  end

  defp with_provider(module, fun) do
    previous = Application.get_env(:phoenix_kit, :email_provider)
    Application.put_env(:phoenix_kit, :email_provider, module)

    try do
      fun.()
    after
      if previous,
        do: Application.put_env(:phoenix_kit, :email_provider, previous),
        else: Application.delete_env(:phoenix_kit, :email_provider)
    end
  end

  test "a dev-mailbox-suppressed send flashes a warning, not a success" do
    with_provider(SuppressedProvider, fn ->
      assert {:noreply, socket} =
               EmailsLive.handle_info({:send_test_email, "ann@example.com", nil}, socket())

      assert socket.assigns.flash["warning"] =~ "Not sent"
      refute Map.has_key?(socket.assigns.flash, "info")
    end)
  end

  test "an undeliverable recipient flashes a warning naming the recipient" do
    with_provider(UndeliverableProvider, fn ->
      assert {:noreply, socket} =
               EmailsLive.handle_info({:send_test_email, "ann@example.com", nil}, socket())

      assert socket.assigns.flash["warning"] =~ "ann@example.com"
      refute Map.has_key?(socket.assigns.flash, "info")
    end)
  end

  test "a queue hand-over says the message goes out when the queue runs" do
    with_provider(QueuedProvider, fn ->
      assert {:noreply, socket} =
               EmailsLive.handle_info({:send_test_email, "ann@example.com", nil}, socket())

      assert socket.assigns.flash["info"] =~ "send queue"
      refute Map.has_key?(socket.assigns.flash, "warning")
    end)
  end
end
