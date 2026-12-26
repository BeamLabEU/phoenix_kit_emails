defmodule PhoenixKit.Modules.Emails.Web.RelatedAndFailedTest do
  @moduledoc """
  Three admin pages against rows, driven the way LiveView drives them (there
  is no router in this package): the details page's "related emails", the
  list's `?template_name` filter that its link goes to, and the queue page's
  "failed in the last 24 hours".
  """
  use PhoenixKitEmails.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.Web.Details
  alias PhoenixKit.Modules.Emails.Web.Emails, as: EmailsLive
  alias PhoenixKit.Modules.Emails.Web.Queue
  alias PhoenixKitEmails.Test.Repo

  setup do
    {:ok, _} = Emails.enable_system()
    :ok
  end

  defp socket, do: %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}

  defp log_with(attrs) do
    {:ok, log} =
      Log.create_log(
        Map.merge(
          %{
            message_id: "web-#{System.unique_integer([:positive, :monotonic])}",
            to: "someone@example.com",
            from: "sender@example.com",
            provider: "aws_ses",
            status: "sent",
            sent_at: DateTime.utc_now()
          },
          attrs
        )
      )

    log
  end

  defp details_of(log) do
    {:ok, socket} = Details.mount(%{"id" => log.uuid}, %{}, socket())
    socket
  end

  describe "the details page's related emails" do
    test "an email with neither a campaign nor a template has none" do
      for _ <- 1..3, do: log_with(%{})
      log = log_with(%{})

      assert details_of(log).assigns.related_emails == []
    end

    test "an email with a template is related to the others of that template" do
      mine = log_with(%{template_name: "welcome"})
      other = log_with(%{template_name: "welcome"})
      log_with(%{template_name: "magic_link"})
      log_with(%{})

      assert [%{uuid: uuid}] = details_of(mine).assigns.related_emails
      assert uuid == other.uuid
    end

    test "the \"view all\" link of template-related mail carries the template" do
      mine = log_with(%{template_name: "welcome"})
      for _ <- 1..6, do: log_with(%{template_name: "welcome"})

      socket = details_of(mine)

      html =
        render_component(&Details.render/1, Map.delete(socket.assigns, :__changed__),
          endpoint: PhoenixKitEmails.Test.StubEndpoint
        )

      assert html =~ "View all 6 related emails"
      [button] = Regex.run(~r/<button[^>]*>\s*View all 6 related emails/, html)
      assert button =~ ~s(phx-value-template_name="welcome")
      refute button =~ "phx-value-campaign_id"

      assert {:noreply, socket} =
               Details.handle_event("view_related", %{"template_name" => "welcome"}, socket)

      assert {:live, :redirect, %{to: to}} = socket.redirected
      assert to =~ "template_name=welcome"
    end
  end

  describe "the list's ?template_name filter" do
    test "narrows the list, and the export link carries it" do
      log_with(%{template_name: "welcome", subject: "Welcome subject"})
      log_with(%{template_name: "magic_link", subject: "Magic subject"})

      {:ok, socket} = EmailsLive.mount(%{}, %{}, socket())

      {:noreply, socket} =
        EmailsLive.handle_params(
          %{"template_name" => "welcome"},
          "http://localhost/admin/emails",
          socket
        )

      assert [%{subject: "Welcome subject"}] = socket.assigns.logs

      html =
        render_component(&EmailsLive.render/1, Map.delete(socket.assigns, :__changed__),
          endpoint: PhoenixKitEmails.Test.StubEndpoint
        )

      assert html =~ "template_name=welcome"
    end
  end

  describe "the queue page's failed emails" do
    test "lists and counts the last 24 hours only" do
      now = DateTime.utc_now()
      recent = log_with(%{status: "failed", sent_at: nil, failed_at: DateTime.add(now, -3600)})

      old =
        log_with(%{status: "failed", sent_at: nil, failed_at: DateTime.add(now, -21 * 86_400)})

      Repo.update_all(from(l in Log, where: l.uuid == ^old.uuid),
        set: [inserted_at: DateTime.add(DateTime.truncate(now, :second), -21 * 86_400)]
      )

      {:ok, socket} = Queue.mount(%{}, %{}, socket())

      assert [%{uuid: uuid}] = socket.assigns.failed_emails
      assert uuid == recent.uuid
      assert socket.assigns.failed_count == 1
    end

    test "with no recent failure the list is empty, whatever failed before" do
      old_at = DateTime.add(DateTime.utc_now(), -21 * 86_400)
      old = log_with(%{status: "failed", sent_at: nil, failed_at: old_at})

      Repo.update_all(from(l in Log, where: l.uuid == ^old.uuid),
        set: [inserted_at: DateTime.truncate(old_at, :second)]
      )

      {:ok, socket} = Queue.mount(%{}, %{}, socket())

      assert socket.assigns.failed_emails == []
      assert socket.assigns.failed_count == 0
    end
  end

  describe "the queue page is read-only" do
    # Retry used to flip the log to "queued", bump retry_count and wipe the
    # error with no job behind it: the row read "queued" for ever and the
    # failure reason was lost. A log does not hold the message, so there is
    # nothing to re-send from here.
    test "a failed email is listed with its error and no Retry or bulk control" do
      failed =
        log_with(%{
          status: "failed",
          sent_at: nil,
          failed_at: DateTime.utc_now(),
          error_message: "Mailbox unavailable"
        })

      {:ok, socket} = Queue.mount(%{}, %{}, socket())

      html =
        render_component(&Queue.render/1, Map.delete(socket.assigns, :__changed__),
          endpoint: PhoenixKitEmails.Test.StubEndpoint
        )

      assert html =~ "Mailbox unavailable"
      refute html =~ "retry_email"
      refute html =~ "set_bulk_action"
      refute html =~ "Global Hourly Limit"

      assert_raise FunctionClauseError, fn ->
        Queue.handle_event("retry_email", %{"email_uuid" => failed.uuid}, socket)
      end

      reloaded = Repo.get!(Log, failed.uuid)
      assert reloaded.status == "failed"
      assert reloaded.error_message == "Mailbox unavailable"
    end
  end
end
