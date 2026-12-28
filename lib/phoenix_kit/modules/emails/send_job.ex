defmodule PhoenixKit.Modules.Emails.SendJob do
  @moduledoc """
  Delivers one queued message.

  `PhoenixKit.Modules.Emails.Queue` enqueues the serialized `Swoosh.Email`; this
  worker rebuilds it and hands it back to `PhoenixKit.Mailer.deliver_email/2`
  (or to `deliver_via_integration/3` on the connection it was queued from, when
  the job carries an `integration_uuid`) with `skip_queue: true` and `already_intercepted: true`, so the real send takes
  the ordinary path — recipient blocklist, integration-or-static-mailer choice,
  post-send tracking — without being offered back to the queue it just came from
  and without being run through interception a second time.

  The message also carries its `X-PhoenixKit-Log-Id` header across the hop, so
  `handle_after_send/2` updates the row this message already has. The
  interceptor's own idempotency check on that header stays as a second line of
  defence for a core old enough not to know `already_intercepted`.

  ## Delivery is at-least-once

  If an HTTP relay accepts the message but the connection drops before its
  reply, the send looks like a failure, Oban retries, and the recipient gets the
  mail twice (up to `max_attempts`). That is inherent to handing delivery to a queue
  — it is why authentication mail is excluded by default, and why a caller that
  cannot tolerate a duplicate should pass `queue: false`.

  Where the error says the message may have left (`SendOutcome.classify/1`),
  the job is cancelled instead of retried and the log row closes as `delayed`,
  outcome unknown. An HTTP request whose connection dropped, or that timed out
  in a client that does not say in which phase, is still retried, so a duplicate
  remains possible there.

  ## Host setup

  The `:emails` queue must exist in the **host application's** Oban config — a
  package cannot add a queue to someone else's supervision tree:

      config :my_app, Oban, queues: [emails: 10, ...]

  Without it the jobs simply sit in `available` forever, which is why
  `Queue.status/0` is surfaced on the settings page.
  """

  use Oban.Worker,
    queue: :emails,
    max_attempts: 5

  require Logger

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Interceptor
  alias PhoenixKit.Modules.Emails.Queue
  alias PhoenixKit.Modules.Emails.SendOutcome
  alias PhoenixKit.Modules.Emails.Web.SendErrorMessage

  @log_header "X-PhoenixKit-Log-Id"

  defmodule Raised do
    @moduledoc """
    What the job raises in place of an exception from a send: the original's
    name and its masked message, so Oban records no more than that.
    """
    defexception [:message]
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"email" => email_args} = args} = job) do
    email = Queue.deserialize(email_args)
    opts = args |> Map.get("opts", %{}) |> Queue.deserialize_opts()

    send_opts = opts |> Keyword.put(:skip_queue, true) |> Keyword.put(:already_intercepted, true)

    case deliver(email, Keyword.get(opts, :integration_uuid), send_opts) do
      {:ok, _result} ->
        :ok

      # The recipient was blocklisted (hard bounce, complaint, manual block)
      # between enqueue and dequeue. `deliver_email/2` refuses before it ever
      # reaches the after-send hook, so retrying can only fail the same way five
      # more times — and the log row would sit at "queued" forever. Cancel and
      # close the row out instead.
      {:error, {:blocked, _} = reason} ->
        Logger.info(
          "[Emails.SendJob] recipient blocked, cancelling: #{SendErrorMessage.log_reason(reason)}"
        )

        # A readable sentence, not an inspected tuple: this lands in the log
        # row's error_message column, which an operator reads in the UI. The row
        # is "rejected" (a permanent block), not "failed" (a retryable error) —
        # analytics count failed as a transient failure rate.
        reject_log(args, "Recipient is on the blocklist")
        {:cancel, :recipient_blocked}

      {:error, reason} ->
        case SendOutcome.classify(reason) do
          # The server may have the message, so a retry risks sending it twice:
          # cancel, and close the row as "outcome unknown" rather than "failed".
          {:uncertain, sentence} ->
            Logger.warning(
              "[Emails.SendJob] send outcome unknown, not retrying: #{SendErrorMessage.log_reason(reason)}"
            )

            uncertain_log(args, sentence <> " Not retried, to avoid a duplicate.")
            {:cancel, job_error(reason)}

          :retry ->
            retry_or_cancel(job, args, reason)
        end
    end
  rescue
    error ->
      # A raise (an adapter that throws instead of returning `{:error, _}`, a
      # pool timeout, a malformed body) never reaches core's after-send hook, so
      # unlike the `{:error, _}` branch above nothing has touched the log row —
      # it is still "queued". Oban's own handling still applies (we reraise, so
      # the attempt is recorded and retried), but on the last attempt the job is
      # discarded and nothing else will ever close that row: it would read
      # "queued" forever, the exact silent state this module's status card
      # exists to eliminate.
      if last_attempt?(job), do: fail_log(args, Exception.message(error))

      # Oban writes the raised exception and its stacktrace into the job's
      # errors, and either can hold the mail or the connection config: the
      # message by quoting a value, a frame by carrying the call's arguments.
      reraise __MODULE__.Raised,
              [message: describe_raised(error)],
              without_arguments(__STACKTRACE__)
  end

  def perform(%Oban.Job{args: args}) do
    # A job without an email is unrecoverable — discard rather than retry five
    # times against the same malformed args.
    # The keys only: the values can be a whole message, sign-in links included.
    Logger.error("[Emails.SendJob] malformed job args: #{inspect(Map.keys(args))}")
    {:cancel, :malformed_args}
  end

  # Oban writes what the job returns into its errors, where it stays for as long
  # as the job does.
  defp job_error(reason) when is_atom(reason), do: reason
  defp job_error(reason), do: SendErrorMessage.log_reason(reason)

  defp describe_raised(%{__struct__: kind} = error),
    do: "#{inspect(kind)}: #{SendErrorMessage.log_reason(Exception.message(error))}"

  # Each frame keeps its function, arity, file and line: nothing with a value.
  defp without_arguments(stacktrace) do
    Enum.map(stacktrace, fn
      {module, function, arguments, location} ->
        {module, function, arity(arguments), Keyword.take(location, [:file, :line])}

      {function, arguments, location} ->
        {function, arity(arguments), Keyword.take(location, [:file, :line])}
    end)
  end

  defp arity(arguments) when is_list(arguments), do: length(arguments)
  defp arity(arity), do: arity

  # A send treated as not delivered: retried, unless no retry can help.
  defp retry_or_cancel(job, args, reason) do
    case permanent_failure(reason) do
      nil ->
        # Return the error so Oban records it and retries with backoff. A
        # failed send has updated the log row through the after-send hook;
        # an error raised before the send (a connection that is not set up
        # yet) has not, so the last attempt closes a row still "queued".
        Logger.warning("[Emails.SendJob] delivery failed: #{SendErrorMessage.log_reason(reason)}")

        if last_attempt?(job),
          do: fail_queued_log(args, "Not sent: #{SendErrorMessage.log_reason(reason)}")

        {:error, job_error(reason)}

      sentence ->
        # Fails the same way on every retry, and nothing has touched the
        # log row: cancel and close it now.
        Logger.warning(
          "[Emails.SendJob] cannot be sent, cancelling: #{SendErrorMessage.log_reason(reason)}"
        )

        fail_log(args, sentence)
        {:cancel, job_error(reason)}
    end
  end

  # A message queued from `deliver_via_integration/3` goes out on that same
  # connection. No fallback to the default: a connection that is gone fails the
  # job (see permanent_failure/1), it does not send through another account.
  defp deliver(email, uuid, send_opts) when is_binary(uuid) and uuid != "",
    do: PhoenixKit.Mailer.deliver_via_integration(email, uuid, send_opts)

  defp deliver(email, _uuid, send_opts), do: PhoenixKit.Mailer.deliver_email(email, send_opts)

  # Errors core returns before anything was sent that no retry can change.
  defp permanent_failure(:deleted),
    do: "The connection this message was queued for no longer exists"

  defp permanent_failure({:smtp_endpoint_refused, _}),
    do: "The connection's SMTP server is refused by the send policy"

  defp permanent_failure({:unsupported_provider, _}),
    do: "The connection's provider cannot send email"

  defp permanent_failure(:unsupported_provider),
    do: "The connection's provider cannot send email"

  defp permanent_failure(_reason), do: nil

  defp fail_queued_log(args, reason) do
    with log_uuid when is_binary(log_uuid) <- args_log_uuid(args),
         %Emails.Log{status: "queued"} = log <- Emails.get_log(log_uuid) do
      Interceptor.update_after_failure(log, reason)
    end

    :ok
  rescue
    error ->
      Logger.warning("[Emails.SendJob] could not close the log row: #{Exception.message(error)}")
      :ok
  end

  # This job will not run again, and the log row written before the hop is still
  # "queued"; nothing else will close it out.
  #
  # Reads the uuid straight out of the job args rather than off the rebuilt
  # email, so it works from the rescue clause too (where a deserialize that
  # raised leaves no email to read).
  defp fail_log(args, reason) do
    with log_uuid when is_binary(log_uuid) <- args_log_uuid(args),
         %Emails.Log{} = log <- Emails.get_log(log_uuid) do
      Interceptor.update_after_failure(log, reason)
    end

    :ok
  rescue
    error ->
      Logger.warning("[Emails.SendJob] could not close the log row: #{Exception.message(error)}")
      :ok
  end

  # Same as fail_log/2 but closes the row as "rejected" — the recipient was
  # blocklisted between enqueue and dequeue, a permanent state, not a
  # retryable failure.
  defp reject_log(args, reason) do
    with log_uuid when is_binary(log_uuid) <- args_log_uuid(args),
         %Emails.Log{} = log <- Emails.get_log(log_uuid) do
      Emails.Log.mark_as_rejected(log, reason)
    end

    :ok
  rescue
    error ->
      Logger.warning("[Emails.SendJob] could not reject the log row: #{Exception.message(error)}")
      :ok
  end

  defp uncertain_log(args, reason) do
    with log_uuid when is_binary(log_uuid) <- args_log_uuid(args),
         %Emails.Log{} = log <- Emails.get_log(log_uuid) do
      Interceptor.update_after_uncertain_send(log, reason)
    end

    :ok
  rescue
    error ->
      Logger.warning("[Emails.SendJob] could not close the log row: #{Exception.message(error)}")
      :ok
  end

  defp args_log_uuid(%{"email" => %{"headers" => headers}}) when is_map(headers),
    do: Map.get(headers, @log_header)

  defp args_log_uuid(_args), do: nil

  # `attempt` is 1-based and already incremented for the run in progress, so on
  # the final run it equals `max_attempts` — after this one Oban discards.
  defp last_attempt?(%Oban.Job{attempt: attempt, max_attempts: max})
       when is_integer(attempt) and is_integer(max),
       do: attempt >= max

  defp last_attempt?(_job), do: false
end
