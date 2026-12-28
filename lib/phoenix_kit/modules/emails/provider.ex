defmodule PhoenixKit.Modules.Emails.Provider do
  @moduledoc """
  Unified email provider for PhoenixKit.

  Implements the `PhoenixKit.Email.Provider` behaviour, which core's
  `PhoenixKit.Mailer` calls through `Provider.current()`. The `@behaviour`
  declaration is load-bearing: without it the compiler cannot verify that this
  module actually satisfies the contract, so a callback added (or changed) in
  core would compile clean here and only blow up at runtime, in the send path.
  """

  @behaviour PhoenixKit.Email.Provider

  require Logger

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Interceptor
  alias PhoenixKit.Modules.Emails.Queue
  alias PhoenixKit.Modules.Emails.Utils

  # Interception — delegates to Interceptor

  @impl PhoenixKit.Email.Provider
  def intercept_before_send(email, opts), do: Interceptor.intercept_before_send(email, opts)

  # `maybe_enqueue/2` is an OPTIONAL callback of the behaviour (the queue hook).
  @impl PhoenixKit.Email.Provider
  def maybe_enqueue(email, opts), do: Queue.maybe_enqueue(email, opts)

  @doc """
  Tells core that a queued message keeps the connection it was sent through.

  `Queue` keeps the `:integration_uuid` core passes with a
  `PhoenixKit.Mailer.deliver_via_integration/3` send, and `SendJob` re-sends on
  that connection, never on the default. Core looks for this function (with
  `function_exported?/3`, as for `maybe_enqueue/2`) before it offers such sends
  to the queue; a package without it gets them sent inline.
  """
  @spec queues_integration_sends? :: true
  def queues_integration_sends?, do: true

  @impl PhoenixKit.Email.Provider
  def handle_after_send(email, result) do
    case get_in(email.headers, ["X-PhoenixKit-Log-Id"]) do
      nil ->
        :ok

      log_uuid ->
        case Emails.get_log(log_uuid) do
          nil ->
            :ok

          log ->
            case result do
              {:ok, response} ->
                Interceptor.update_after_send(log, response)

              # The relay may have taken the message and then stopped answering
              # (core's SMTP deadline expired, or the adapter raised mid-send):
              # neither "sent" nor "failed". SendJob maps this to "delayed" for
              # queued sends; the inline path (auth mail, attachments,
              # queue: false, hosts without an :emails queue) never had the
              # mapping, so the row read "failed" for a mail that may have been
              # delivered — and an operator resending it would duplicate it.
              {:error, {:delivery_exception, _}} ->
                Interceptor.update_after_uncertain_send(log, uncertain_send_message())

              {:error, error} ->
                Interceptor.update_after_failure(log, error)

              _ ->
                :ok
            end
        end
    end
  rescue
    error ->
      Logger.error("Failed to update email tracking: #{inspect(error)}")
      :ok
  end

  # The sentence the log row's error_message column carries for an
  # uncertain-outcome send, matching the one SendJob writes for the same
  # outcome on the queued path.
  defp uncertain_send_message do
    "Outcome unknown: the relay stopped answering after the message was handed over, " <>
      "so it may have been sent."
  end

  # AWS config — delegates to main Emails module

  @impl PhoenixKit.Email.Provider
  def get_aws_region, do: Emails.get_aws_region()

  @impl PhoenixKit.Email.Provider
  def get_aws_access_key, do: Emails.get_aws_access_key()

  @impl PhoenixKit.Email.Provider
  def get_aws_secret_key, do: Emails.get_aws_secret_key()

  @impl PhoenixKit.Email.Provider
  def aws_configured?, do: Emails.aws_configured?()

  # Provider detection — delegates to Emails.Utils

  @impl PhoenixKit.Email.Provider
  def adapter_to_provider_name(adapter, default) do
    Utils.adapter_to_provider_name(adapter, default)
  end

  # Test tracking email — sends a test email with tracking enabled

  @impl PhoenixKit.Email.Provider
  def send_test_tracking_email(recipient_email, user_uuid) do
    # Core's sender resolution, so the test mail is sent from the address every
    # other kit email uses: the Sender Identity setting, then the config, then
    # core's built-in default. (A field saved BLANK falls back too.)
    from_email = PhoenixKit.Mailer.get_from_email()
    from_name = PhoenixKit.Mailer.get_from_name()
    timestamp = DateTime.utc_now() |> Calendar.strftime("%Y-%m-%d %H:%M:%S UTC")

    base =
      Swoosh.Email.new()
      |> Swoosh.Email.to(recipient_email)
      |> Swoosh.Email.from({from_name, from_email})

    email =
      base
      |> Swoosh.Email.subject("Test Tracking Email - #{timestamp}")
      |> Swoosh.Email.html_body("""
      <h1>Test Email</h1>
      <p>This is a test tracking email sent at #{timestamp}.</p>
      <p>Recipient: #{escape_html(recipient_email)}</p>
      """)
      |> Swoosh.Email.text_body("Test Email\nSent at #{timestamp}\nRecipient: #{recipient_email}")

    # The body is built in code above: no template layer builds it (the
    # database template this test used to render is retired).
    PhoenixKit.Mailer.deliver_email(email,
      template_name: "test_email",
      template_source: nil,
      user_uuid: user_uuid,
      source_module: "emails",
      skip_queue: true
    )
  rescue
    error ->
      Logger.error("Failed to send test tracking email: #{inspect(error)}")
      {:error, error}
  end

  # The recipient address is operator-supplied and lands in an HTML body, so
  # escape it — an address like `a<b@c.d` would otherwise inject markup into
  # the recipient's mail client.
  defp escape_html(value) when is_binary(value) do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  defp escape_html(other), do: to_string(other)
end
