defmodule PhoenixKit.Modules.Emails.Log do
  @moduledoc """
  Email logging for PhoenixKit - comprehensive logging in a single module.

  This module provides both the Ecto schema definition and business logic for
  managing emails. It includes email creation tracking, status updates,
  event relationships, and analytics functions.

  ## Schema Fields

  - `message_id`: Internal unique identifier (pk_XXXXX format) generated before sending (required, unique)
  - `aws_message_id`: AWS SES message ID from provider response (optional, unique when present)
  - `to`: Recipient email address (required)
  - `from`: Sender email address (required)
  - `subject`: Email subject line
  - `headers`: JSONB map of email headers (without duplication)
  - `body_preview`: Preview of email content (first 500+ characters)
  - `body_full`: Complete email body content (optional, settings-controlled)
  - `template_name`: Name/identifier of email template used
  - `template_uuid`: Database template row the message was built from, if any
  - `template_source`: Layer that built the message: `"db"`, `"file"` or `"module"`
  - `campaign_id`: Campaign or group identifier for analytics
  - `attachments_count`: Number of email attachments
  - `size_bytes`: Total email size in bytes
  - `retry_count`: Number of send retry attempts
  - `error_message`: Error message if sending failed
  - `status`: Current status (queued, sent, delivered, bounced, opened, clicked, failed, etc.)
  - `queued_at`: Timestamp when email was queued for sending
  - `sent_at`: Timestamp when email was sent
  - `delivered_at`: Timestamp when email was delivered (from provider)
  - `rejected_at`: Timestamp when email was rejected by provider
  - `failed_at`: Timestamp when email send failed
  - `delayed_at`: Timestamp when email delivery was delayed
  - `bounced_at`: Timestamp when email bounced
  - `complained_at`: Timestamp when spam complaint was received
  - `opened_at`: Timestamp when email was first opened
  - `clicked_at`: Timestamp when first link was clicked
  - `configuration_set`: AWS SES configuration set used
  - `message_tags`: JSONB tags for grouping and analytics
  - `provider`: Email provider used (aws_ses, smtp, local, etc.)

  ## Message ID Strategy

  PhoenixKit uses a dual message ID strategy to handle the lifecycle of email tracking:

  ### 1. Internal Message ID (`message_id`)
  - **Format**: `pk_XXXXX` (PhoenixKit prefix + random hex)
  - **Generated**: BEFORE email is sent (in EmailInterceptor)
  - **Purpose**: Primary identifier for database operations
  - **Uniqueness**: Always unique, never null
  - **Usage**: Used in logs, events, and internal correlation

  ### 2. AWS SES Message ID (`aws_message_id`)
  - **Format**: Provider-specific (e.g., AWS SES format)
  - **Generated**: AFTER email is sent (from provider response)
  - **Purpose**: Correlation with AWS SES events (SNS/SQS)
  - **Uniqueness**: Unique when present, nullable
  - **Usage**: Used to match SQS events to email logs

  ### Workflow

  ```
  1. Email Created
     └─> EmailInterceptor generates message_id (pk_12345)
     └─> EmailLog created with message_id = "pk_12345"
     └─> aws_message_id = nil (not yet sent)

  2. Email Sent via AWS SES
     └─> AWS returns MessageId = "0102abc-def-ghi"
     └─> EmailInterceptor updates:
         - message_id stays "pk_12345" (unchanged)
         - aws_message_id = "0102abc-def-ghi"
         - message_tags stores both for debugging

  3. SQS Event Received
     └─> Event contains AWS MessageId = "0102abc-def-ghi"
     └─> SQSProcessor searches:
         a) First by message_id (if starts with pk_)
         b) Then by aws_message_id field
         c) Then in headers/metadata
     └─> Updates EmailLog and creates EmailEvent
  ```

  ### Benefits of Dual Strategy

  - **Early Tracking**: Can create logs before provider response
  - **Event Correlation**: AWS message_id links to SQS events
  - **Robustness**: Multiple search strategies prevent missed events
  - **Debugging**: Both IDs stored in message_tags for troubleshooting
  - **No Duplication**: Partial unique index prevents duplicate aws_message_id

  ### Search Priority in SQSProcessor

  ```elixir
  # 1. Direct message_id search (for internal IDs)
  get_log_by_message_id(message_id)

  # 2. AWS message_id field search (for provider IDs)
  find_by_aws_message_id(aws_message_id)
  ```

  ### Database Constraints

  - `message_id`: UNIQUE NOT NULL
  - `aws_message_id`: PARTIAL UNIQUE (WHERE aws_message_id IS NOT NULL)
  - Composite index: (message_id, aws_message_id) for fast correlation

  ## Core Functions

  ### Email Log Management
  - `list_logs/1` - Get emails with optional filters
  - `get_log!/1` - Get an email log by ID (raises if not found)
  - `get_log_by_message_id/1` - Get log by message ID from provider
  - `create_log/1` - Create a new email log
  - `update_log/2` - Update an existing email log
  - `update_status/2` - Update log status with timestamp
  - `delete_log/1` - Delete an email log

  ### Status Management
  - `mark_as_queued/1` - Mark email as queued with timestamp
  - `mark_as_sent/1` - Mark email as sent with timestamp
  - `mark_as_delivered/2` - Mark email as delivered with timestamp
  - `mark_as_bounced/3` - Mark as bounced with bounce type and reason
  - `mark_as_rejected/2` - Mark as rejected by provider
  - `mark_as_failed/2` - Mark as failed with error reason
  - `mark_as_delayed/2` - Mark as delayed with delay information
  - `mark_as_opened/2` - Mark as opened with timestamp
  - `mark_as_clicked/3` - Mark as clicked with link and timestamp

  ### Analytics Functions
  - `get_stats_for_period/2` - Get statistics for date range
  - `get_campaign_stats/1` - Get statistics for specific campaign
  - `get_engagement_metrics/1` - Calculate open/click rates
  - `get_provider_performance/1` - Provider-specific metrics
  - `get_bounce_analysis/1` - Detailed bounce analysis

  ### System Functions
  - `cleanup_old_logs/1` - Remove logs older than specified days
  - `compress_old_bodies/1` - Compress body_full for old emails
  - `get_logs_for_archival/1` - Get logs ready for archival

  ## Usage Examples

      # Create a new email log
      {:ok, log} = PhoenixKit.Modules.Emails.Log.create_log(%{
        message_id: "msg-abc123",
        to: "user@example.com",
        from: "noreply@myapp.com",
        subject: "Welcome to MyApp",
        template_name: "welcome_email",
        campaign_id: "welcome_series",
        provider: "aws_ses"
      })

      # Update status when delivered
      {:ok, updated_log} = PhoenixKit.Modules.Emails.Log.mark_as_delivered(
        log, UtilsDate.utc_now()
      )

      # Get campaign statistics
      stats = PhoenixKit.Modules.Emails.Log.get_campaign_stats("newsletter_2024")
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  import Ecto.Changeset
  import Ecto.Query

  require Logger

  @derive {JSON.Encoder, except: [:__meta__, :user, :events]}

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Utils
  alias PhoenixKit.Modules.Emails.Web.SendErrorMessage
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.UUID, as: UUIDUtils
  @template_sources ~w(db file module)

  # Statuses whose stored body is kept by compress_old_bodies/1 (same list as
  # the Archiver's preserve_errors).
  @error_statuses ["bounced", "hard_bounced", "soft_bounced", "failed", "rejected", "complaint"]

  # Every status a bounce leaves on a log.
  @bounced_statuses ["bounced", "hard_bounced", "soft_bounced"]

  # The statuses a delivery notice moves on from.
  @pre_delivery_statuses ["queued", "sent", "delayed"]

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  @doc "Every status a bounce leaves on a log."
  @spec bounced_statuses() :: [String.t()]
  def bounced_statuses, do: @bounced_statuses

  @type t :: %__MODULE__{}

  schema "phoenix_kit_email_logs" do
    field(:message_id, :string)
    field(:aws_message_id, :string)
    field(:to, :string)
    field(:from, :string)
    field(:subject, :string)
    field(:headers, :map, default: %{})
    field(:body_preview, :string)
    field(:body_full, :string)
    field(:template_name, :string)
    field(:template_uuid, UUIDv7)
    field(:template_source, :string)
    field(:locale, :string, default: "en")
    field(:campaign_id, :string)
    field(:attachments_count, :integer, default: 0)
    field(:size_bytes, :integer)
    field(:retry_count, :integer, default: 0)
    field(:error_message, :string)
    field(:status, :string, default: "queued")
    field(:queued_at, :utc_datetime)
    field(:sent_at, :utc_datetime)
    field(:delivered_at, :utc_datetime)
    field(:bounced_at, :utc_datetime)
    field(:complained_at, :utc_datetime)
    field(:opened_at, :utc_datetime)
    field(:clicked_at, :utc_datetime)
    field(:rejected_at, :utc_datetime)
    field(:failed_at, :utc_datetime)
    field(:delayed_at, :utc_datetime)
    field(:configuration_set, :string)
    field(:message_tags, :map, default: %{})
    field(:provider, :string, default: "unknown")
    # WHICH account sent this, not just which kind: the uuid of the
    # `PhoenixKit.Integrations` connection the send resolved to. Nullable —
    # every row written before this column existed has no known account, and
    # the stamp is best-effort on the send path (see
    # `PhoenixKit.Modules.Emails.Interceptor`), so an unstamped row must stay
    # a valid row. Added by `PhoenixKit.Modules.Emails.Migrations` V1.
    field(:integration_uuid, UUIDv7)
    # When this row was shipped to cold storage, and the object it landed in.
    # Both nil until an archival run succeeds — "never archived" is the
    # absence of a timestamp, not a sentinel. Added by
    # `PhoenixKit.Modules.Emails.Migrations` V2; they are what lets a run be
    # re-run without re-uploading, and what keeps a trace when the run is
    # configured to leave the rows in place.
    field(:archived_at, :utc_datetime)
    field(:s3_key, :string)
    field(:user_uuid, UUIDv7)

    # Associations
    belongs_to(:user, PhoenixKit.Users.Auth.User,
      foreign_key: :user_uuid,
      references: :uuid,
      define_field: false,
      type: UUIDv7
    )

    has_many(:events, Event,
      foreign_key: :email_log_uuid,
      references: :uuid,
      on_delete: :delete_all
    )

    timestamps(type: :utc_datetime)
  end

  ## --- Schema Functions ---

  @doc """
  Creates a changeset for email log creation and updates.

  Validates required fields and ensures data consistency.
  Sets `queued_at` on new records if not provided. `sent_at` is not set here:
  the column carries `DEFAULT now() NOT NULL` at the database level, so a row
  inserted without it (a send that has not succeeded yet) is stamped with its
  insertion time, and the success paths overwrite it with the actual send
  time. Retention and archival can therefore age every row by `sent_at`.
  """
  def changeset(email_log, attrs) do
    email_log
    |> cast(attrs, [
      :message_id,
      :aws_message_id,
      :to,
      :from,
      :subject,
      :headers,
      :body_preview,
      :body_full,
      :template_name,
      :template_uuid,
      :template_source,
      :locale,
      :campaign_id,
      :attachments_count,
      :size_bytes,
      :retry_count,
      :error_message,
      :status,
      :queued_at,
      :sent_at,
      :delivered_at,
      :bounced_at,
      :complained_at,
      :opened_at,
      :clicked_at,
      :rejected_at,
      :failed_at,
      :delayed_at,
      :configuration_set,
      :message_tags,
      :provider,
      :integration_uuid,
      :archived_at,
      :s3_key,
      :user_uuid
    ])
    |> Utils.replace_nuls()
    |> validate_required([:message_id, :to, :from, :provider])
    |> validate_email_format(:to)
    |> validate_email_format(:from)
    |> validate_inclusion(:template_source, @template_sources)
    |> validate_number(:attachments_count, greater_than_or_equal_to: 0)
    |> validate_number(:size_bytes, greater_than_or_equal_to: 0)
    |> validate_number(:retry_count, greater_than_or_equal_to: 0)
    |> validate_inclusion(:status, [
      "queued",
      "sent",
      "delivered",
      "bounced",
      "hard_bounced",
      "soft_bounced",
      "opened",
      "clicked",
      "failed",
      "rejected",
      "delayed",
      "complaint"
    ])
    |> fit_columns()
    |> unique_constraint(:message_id)
    |> unique_constraint(:aws_message_id)
    # Core creates a second unique index on the column; either can refuse first.
    |> unique_constraint(:aws_message_id, name: :phoenix_kit_email_logs_aws_message_id_uidx)
    |> maybe_set_queued_at()
    |> validate_body_size()
  end

  @email_format ~r/^[^\s]+@[^\s]+\.[^\s]+$/

  @doc """
  The address format this schema accepts.

  Exposed because a `from` that fails it makes every insert fail — which the
  interceptor logs and swallows — so the settings UI needs to warn about the
  address *before* mail starts going out unrecorded. One definition, so the
  warning cannot drift from the rule it warns about.
  """
  @spec email_format_regex() :: Regex.t()
  def email_format_regex, do: @email_format

  defp validate_email_format(changeset, field) do
    validate_format(changeset, field, @email_format, message: "must be a valid email address")
  end

  ## --- Business Logic Functions ---

  @doc """
  Returns a list of emails with optional filters.

  ## Filters

  - `:status` - Filter by status (sent, delivered, bounced, etc.)
  - `:campaign_id` - Filter by campaign
  - `:template_name` - Filter by template
  - `:provider` - Filter by email provider
  - `:from_date` - Emails sent after this date
  - `:to_date` - Emails sent before this date
  - `:recipient` - Filter by recipient email (supports partial match)
  - `:user_uuid` - Filter by associated user UUID
  - `:limit` - Limit number of results (default: 50)
  - `:offset` - Offset for pagination
  - `:preload` - Associations to preload (default: `[]`). The admin list does not
    use `:user`/`:events`, so they are not preloaded by default to avoid loading
    every event row for every listed log on the hot path.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.list_logs(%{status: "bounced", limit: 10})
      [%PhoenixKit.Modules.Emails.Log{}, ...]
  """
  def list_logs(filters \\ %{}) do
    preloads = Map.get(filters, :preload, [])

    base_query()
    |> apply_filters(filters)
    |> apply_pagination(filters)
    |> apply_ordering(filters)
    |> preload(^with_events(preloads))
    |> repo().all()
  end

  # The columns the logs export writes. The stored body and headers are left
  # out: they are the bulk of a row, and the details page shows them.
  @export_fields [
    :uuid,
    :message_id,
    :to,
    :from,
    :subject,
    :status,
    :message_tags,
    :provider,
    :sent_at,
    :delivered_at,
    :opened_at,
    :clicked_at,
    :bounced_at,
    :campaign_id,
    :template_name,
    :size_bytes,
    :retry_count,
    :error_message
  ]

  @doc """
  Lists logs for an export: the same filters, paging and ordering as
  `list_logs/1`, but each row is a map of the exported columns only (no
  `body_full`, `headers` or other bulky fields).
  """
  def list_logs_for_export(filters \\ %{}) do
    base_query()
    |> apply_filters(filters)
    |> apply_pagination(filters)
    |> apply_ordering(filters)
    |> select([log: l], map(l, ^@export_fields))
    |> repo().all()
  end

  @doc """
  Counts emails with optional filtering (without loading all records).

  ## Parameters

  - `filters` - Map of filters to apply (optional)

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.count_logs(%{status: "bounced"})
      42
  """
  def count_logs(filters \\ %{}) do
    base_query()
    |> apply_filters(filters)
    |> repo().aggregate(:count)
  end

  @doc """
  Gets a single email log by ID or UUID.

  Accepts integer ID, UUID string, or string-formatted integer.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.get_log(123)
      %PhoenixKit.Modules.Emails.Log{}

      iex> PhoenixKit.Modules.Emails.Log.get_log("550e8400-e29b-41d4-a716-446655440000")
      %PhoenixKit.Modules.Emails.Log{}

      iex> PhoenixKit.Modules.Emails.Log.get_log(999)
      nil
  """
  def get_log(id) when is_binary(id) do
    if UUIDUtils.valid?(id) do
      __MODULE__
      |> where([l], l.uuid == ^id)
      |> preload(^with_events([:user, :events]))
      |> repo().one()
    else
      nil
    end
  end

  def get_log(_), do: nil

  @doc """
  Same as `get_log/1`, but raises `Ecto.NoResultsError` if not found.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.get_log!("018f1234-5678-7890-abcd-ef1234567890")
      %PhoenixKit.Modules.Emails.Log{}

      iex> PhoenixKit.Modules.Emails.Log.get_log!("00000000-0000-0000-0000-000000000000")
      ** (Ecto.NoResultsError)
  """
  def get_log!(id) do
    case get_log(id) do
      nil -> raise Ecto.NoResultsError, queryable: __MODULE__
      log -> log
    end
  end

  @doc """
  Gets a single email log by message ID from the email provider.

  Returns nil if not found.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.get_log_by_message_id("msg-abc123")
      %PhoenixKit.Modules.Emails.Log{}

      iex> PhoenixKit.Modules.Emails.Log.get_log_by_message_id("nonexistent")
      nil
  """
  def get_log_by_message_id(message_id) when is_binary(message_id) do
    if askable?(message_id), do: lookup_by_message_id(message_id)
  end

  # No stored id holds a NUL, and Postgres refuses one even as a value to
  # compare with: a lookup by such an id would raise, every time it is tried.
  defp askable?(id), do: not String.contains?(id, <<0>>)

  defp lookup_by_message_id(message_id) do
    # First try to find by internal message_id (pk_ prefix)
    log =
      __MODULE__
      |> where([l], l.message_id == ^message_id)
      |> preload(^with_events([:user, :events]))
      |> repo().one()

    # If not found and message_id looks like AWS format, try aws_message_id field
    if is_nil(log) and not String.starts_with?(message_id, "pk_") do
      __MODULE__
      |> where([l], l.aws_message_id == ^message_id)
      |> preload(^with_events([:user, :events]))
      |> repo().one()
    else
      log
    end
  end

  @doc """
  Finds an email log by AWS message ID.

  This function looks for logs where the AWS SES message ID might be stored
  in the message_id field after sending.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.find_by_aws_message_id("abc123-aws")
      {:ok, %PhoenixKit.Modules.Emails.Log{}}

      iex> PhoenixKit.Modules.Emails.Log.find_by_aws_message_id("nonexistent")
      {:error, :not_found}
  """
  def find_by_aws_message_id(aws_message_id) when is_binary(aws_message_id) do
    # Match against the dedicated, indexed aws_message_id column (and the
    # message_id column for internal pk_ ids). The legacy unindexed JSONB
    # headers fallback was removed: it caused a sequential scan on the hot SQS
    # lookup path now that aws_message_id is a first-class indexed column.
    if askable?(aws_message_id),
      do: find_by_direct_aws_id(aws_message_id),
      else: {:error, :not_found}
  end

  # Direct search using dedicated aws_message_id field
  defp find_by_direct_aws_id(aws_message_id) do
    case __MODULE__
         |> where([l], l.aws_message_id == ^aws_message_id)
         |> or_where([l], l.message_id == ^aws_message_id)
         |> preload(^with_events([:user, :events]))
         |> repo().one() do
      nil -> {:error, :not_found}
      log -> {:ok, log}
    end
  end

  @doc """
  Whether any log matches `message_id` on either the internal `message_id`
  or the provider `aws_message_id` column.

  A cheap existence check — no preloads, no struct load — used to tell an
  email this app actually sent from foreign mail before running the fuller
  (preloading) lookup cascade. See `BrevoPollingJob.process_event/1`: on a
  shared Brevo account most polled events are for mail this app never sent,
  and this single indexed `SELECT ... LIMIT 1` replaces the three
  preloading queries the not-found path would otherwise run per event.
  """
  def exists_by_any_message_id?(message_id) when is_binary(message_id) do
    query =
      where(__MODULE__, [l], l.aws_message_id == ^message_id or l.message_id == ^message_id)

    askable?(message_id) and repo().exists?(query)
  end

  def exists_by_any_message_id?(_), do: false

  @doc """
  Creates an email log.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.create_log(%{message_id: "abc", to: "user@test.com"})
      {:ok, %PhoenixKit.Modules.Emails.Log{}}

      iex> PhoenixKit.Modules.Emails.Log.create_log(%{message_id: ""})
      {:error, %Ecto.Changeset{}}
  """
  def create_log(attrs \\ %{}) do
    %__MODULE__{}
    |> changeset(attrs)
    |> repo().insert()
  end

  @doc """
  Updates an email log.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.update_log(log, %{status: "delivered"})
      {:ok, %PhoenixKit.Modules.Emails.Log{}}

      iex> PhoenixKit.Modules.Emails.Log.update_log(log, %{to: ""})
      {:error, %Ecto.Changeset{}}
  """
  def update_log(%__MODULE__{} = email_log, attrs) do
    case email_log |> changeset(attrs) |> repo().update() do
      {:ok, updated_log} = ok ->
        maybe_broadcast_status_change(email_log, updated_log)
        ok

      error ->
        error
    end
  end

  # `update_log/2`, except that a provider message id the row cannot take
  # (longer than its column, or held by another row, such as one made for an
  # early notice) costs the id only: the rest of the change is written.
  @doc false
  def update_log_sparing_id(%__MODULE__{} = email_log, attrs) do
    case update_log(email_log, attrs) do
      {:error, %Ecto.Changeset{errors: [_ | _] = errors} = refused} = error ->
        if Enum.all?(errors, &refused_message_id?/1) do
          Logger.warning("Message id not stored on the email log", %{
            log_uuid: email_log.uuid,
            reason: SendErrorMessage.log_reason(refused)
          })

          update_log(email_log, Map.delete(attrs, :aws_message_id))
        else
          error
        end

      other ->
        other
    end
  end

  defp refused_message_id?({:aws_message_id, {_message, options}}),
    do: options[:validation] == :length or options[:constraint] == :unique

  defp refused_message_id?(_error), do: false

  # Broadcast a lightweight status-change event so admin LiveViews (the emails
  # list) can refresh the affected row. update_log/2 is the chokepoint for ALL
  # updates — including header-only backfills and no-op writes — so we only
  # broadcast when the status actually changed, to avoid reload storms.
  # Best-effort: a PubSub failure (raise or exit) must never break the DB write.
  defp maybe_broadcast_status_change(%__MODULE__{status: status}, %__MODULE__{status: status}),
    do: :ok

  defp maybe_broadcast_status_change(_previous, %__MODULE__{} = log) do
    case PhoenixKit.Config.pubsub_server() do
      nil ->
        :ok

      server ->
        Phoenix.PubSub.broadcast(
          server,
          Emails.email_status_topic(),
          {:email_log_updated, %{uuid: log.uuid, status: log.status}}
        )
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc """
  Updates the status of an email log.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.update_status(log, "delivered")
      {:ok, %PhoenixKit.Modules.Emails.Log{}}
  """
  def update_status(%__MODULE__{} = email_log, status) when is_binary(status) do
    update_log(email_log, %{status: status})
  end

  @doc """
  Marks an email as delivered with timestamp.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.mark_as_delivered(log, UtilsDate.utc_now())
      {:ok, %PhoenixKit.Modules.Emails.Log{}}
  """
  def mark_as_delivered(%__MODULE__{} = email_log, delivered_at \\ nil) do
    update_log(email_log, delivery_changes(email_log, delivered_at || UtilsDate.utc_now()))
  end

  @doc """
  The changes a delivery notice makes to a log.

  A log moves to "delivered" only from a status that precedes delivery
  (#{Enum.join(@pre_delivery_statuses, ", ")}). A notice that arrives late or
  again (an SQS redelivery, Brevo's re-read of yesterday's events) finds the
  log already at opened, clicked, complaint or a bounce, and must not take it
  back to "delivered": it then only fills `delivered_at` when that is empty.
  """
  @spec delivery_changes(t(), DateTime.t()) :: map()
  def delivery_changes(%__MODULE__{status: status}, delivered_at)
      when status in @pre_delivery_statuses do
    %{status: "delivered", delivered_at: delivered_at}
  end

  def delivery_changes(%__MODULE__{delivered_at: nil}, delivered_at),
    do: %{delivered_at: delivered_at}

  def delivery_changes(%__MODULE__{}, _delivered_at), do: %{}

  @doc """
  The changes a bounce notice may make to a log, from the changes it would
  make (`:status`, `:bounced_at`, optionally `:error_message`). Shared by the
  SQS and SNS webhook paths.

  - A log at `complaint` or `hard_bounced` keeps its status (and error
    message): a later soft or untyped bounce does not take it back.
  - An untyped `bounced` does not replace `soft_bounced`.
  - The first bounce's `bounced_at` is kept.
  """
  @spec bounce_changes(t(), map()) :: map()
  def bounce_changes(%__MODULE__{} = log, %{} = changes) do
    changes =
      if keep_bounce_status?(log.status, Map.get(changes, :status)),
        do: Map.drop(changes, [:status, :error_message]),
        else: changes

    if is_nil(log.bounced_at), do: changes, else: Map.delete(changes, :bounced_at)
  end

  defp keep_bounce_status?(current, _new) when current in ["complaint", "hard_bounced"], do: true
  defp keep_bounce_status?("soft_bounced", "bounced"), do: true
  defp keep_bounce_status?(_current, _new), do: false

  @doc """
  Marks an email as bounced with type and reason.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.mark_as_bounced(log, "hard", "No such user")
      {:ok, %PhoenixKit.Modules.Emails.Log{}}
  """
  def mark_as_bounced(%__MODULE__{} = email_log, bounce_type, reason \\ nil) do
    repo().transaction(fn ->
      # Determine correct status based on bounce type
      status =
        case bounce_type do
          "hard" -> "hard_bounced"
          "soft" -> "soft_bounced"
          _ -> "bounced"
        end

      # Update log status with timestamp
      {:ok, updated_log} =
        update_log(email_log, %{
          status: status,
          bounced_at: UtilsDate.utc_now()
        })

      # Create bounce event
      Event.create_event(%{
        email_log_uuid: updated_log.uuid,
        event_type: "bounce",
        event_data: %{
          bounce_type: bounce_type,
          reason: reason
        },
        bounce_type: bounce_type
      })

      updated_log
    end)
  end

  @doc """
  Marks an email as opened with timestamp.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.mark_as_opened(log, UtilsDate.utc_now())
      {:ok, %PhoenixKit.Modules.Emails.Log{}}
  """
  def mark_as_opened(%__MODULE__{} = email_log, opened_at \\ nil) do
    opened_at = opened_at || UtilsDate.utc_now()

    repo().transaction(fn ->
      # Only update status if not already at a higher engagement level
      new_status =
        if email_log.status in ["sent", "delivered"], do: "opened", else: email_log.status

      # Preserve "first opened" semantics: only set opened_at if not already set
      changes =
        %{status: new_status}
        |> put_new_timestamp(:opened_at, email_log.opened_at, opened_at)

      {:ok, updated_log} = update_log(email_log, changes)

      # Create open event
      Event.create_event(%{
        email_log_uuid: updated_log.uuid,
        event_type: "open",
        occurred_at: opened_at
      })

      updated_log
    end)
  end

  @doc """
  Marks an email as clicked with link URL and timestamp.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.mark_as_clicked(log, "https://example.com", UtilsDate.utc_now())
      {:ok, %PhoenixKit.Modules.Emails.Log{}}
  """
  def mark_as_clicked(%__MODULE__{} = email_log, link_url, clicked_at \\ nil) do
    clicked_at = clicked_at || UtilsDate.utc_now()

    repo().transaction(fn ->
      # Clicked is the highest engagement level, but never downgrade a terminal
      # status (bounced/complaint/rejected/failed) back to "clicked".
      new_status =
        if email_log.status in ["sent", "delivered", "opened"],
          do: "clicked",
          else: email_log.status

      # Preserve "first clicked" semantics: only set clicked_at if not already set
      changes =
        %{status: new_status}
        |> put_new_timestamp(:clicked_at, email_log.clicked_at, clicked_at)

      {:ok, updated_log} = update_log(email_log, changes)

      # Create click event
      Event.create_event(%{
        email_log_uuid: updated_log.uuid,
        event_type: "click",
        occurred_at: clicked_at,
        link_url: link_url
      })

      updated_log
    end)
  end

  @doc """
  Marks an email as queued with timestamp.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.mark_as_queued(log)
      {:ok, %PhoenixKit.Modules.Emails.Log{}}
  """
  def mark_as_queued(%__MODULE__{} = email_log, queued_at \\ nil) do
    queued_at = queued_at || UtilsDate.utc_now()

    update_log(email_log, %{
      status: "queued",
      queued_at: queued_at
    })
  end

  @doc """
  Marks an email as sent with timestamp.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.mark_as_sent(log)
      {:ok, %PhoenixKit.Modules.Emails.Log{}}
  """
  def mark_as_sent(%__MODULE__{} = email_log, sent_at \\ nil) do
    sent_at = sent_at || UtilsDate.utc_now()

    update_log(email_log, %{
      status: "sent",
      sent_at: sent_at
    })
  end

  @doc """
  Marks an email as rejected by provider with reason.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.mark_as_rejected(log, "Invalid recipient")
      {:ok, %PhoenixKit.Modules.Emails.Log{}}
  """
  def mark_as_rejected(%__MODULE__{} = email_log, reason, rejected_at \\ nil) do
    rejected_at = rejected_at || UtilsDate.utc_now()

    update_log(email_log, %{
      status: "rejected",
      rejected_at: rejected_at,
      error_message: reason
    })
  end

  @doc """
  Marks an email as failed with error reason.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.mark_as_failed(log, "Connection timeout")
      {:ok, %PhoenixKit.Modules.Emails.Log{}}
  """
  def mark_as_failed(%__MODULE__{} = email_log, reason, failed_at \\ nil) do
    failed_at = failed_at || UtilsDate.utc_now()

    repo().transaction(fn ->
      # Update log status with timestamp
      {:ok, updated_log} =
        update_log(email_log, %{
          status: "failed",
          failed_at: failed_at,
          error_message: reason
        })

      # Create failed event
      Event.create_event(%{
        email_log_uuid: updated_log.uuid,
        event_type: "failed",
        event_data: %{
          reason: reason
        },
        failure_reason: reason
      })

      updated_log
    end)
  end

  @doc """
  Marks an email as delayed with delay information.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.mark_as_delayed(log, "Temporary mailbox unavailable")
      {:ok, %PhoenixKit.Modules.Emails.Log{}}
  """
  def mark_as_delayed(%__MODULE__{} = email_log, delay_info \\ nil, delayed_at \\ nil) do
    delayed_at = delayed_at || UtilsDate.utc_now()

    update_log(email_log, %{
      status: "delayed",
      delayed_at: delayed_at,
      error_message: delay_info
    })
  end

  @doc """
  Deletes an email log.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.delete_log(log)
      {:ok, %PhoenixKit.Modules.Emails.Log{}}

      iex> PhoenixKit.Modules.Emails.Log.delete_log(log)
      {:error, %Ecto.Changeset{}}
  """
  def delete_log(%__MODULE__{} = email_log) do
    repo().delete(email_log)
  end

  ## --- Analytics Functions ---

  @doc """
  Gets statistics for a specific time period.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.get_stats_for_period(~U[2024-01-01 00:00:00Z], ~U[2024-01-31 23:59:59Z])
      %{total_sent: 1500, delivered: 1450, bounced: 30, opened: 800, clicked: 200}
  """
  def get_stats_for_period(start_date, end_date) do
    # Single grouped query with conditional counts (mirrors get_provider_performance)
    # instead of one aggregate round-trip per status.
    from(l in __MODULE__,
      where: l.sent_at >= ^start_date and l.sent_at <= ^end_date,
      select: %{
        total_sent: count(l.uuid),
        delivered:
          count(
            fragment("CASE WHEN ? IN ('delivered', 'opened', 'clicked') THEN 1 END", l.status)
          ),
        bounced:
          count(
            fragment(
              "CASE WHEN ? IN ('bounced', 'hard_bounced', 'soft_bounced') THEN 1 END",
              l.status
            )
          ),
        complained: count(fragment("CASE WHEN ? = 'complaint' THEN 1 END", l.status)),
        opened: count(fragment("CASE WHEN ? IN ('opened', 'clicked') THEN 1 END", l.status)),
        clicked: count(fragment("CASE WHEN ? = 'clicked' THEN 1 END", l.status)),
        failed: count(fragment("CASE WHEN ? = 'failed' THEN 1 END", l.status))
      }
    )
    |> repo().one()
  end

  @doc """
  Gets statistics for a specific campaign.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.get_campaign_stats("newsletter_2024")
      %{total_sent: 500, delivery_rate: 96.0, open_rate: 25.0, click_rate: 5.0}
  """
  def get_campaign_stats(campaign_id) when is_binary(campaign_id) do
    base_query = from(l in __MODULE__, where: l.campaign_id == ^campaign_id)

    total = repo().aggregate(base_query, :count)

    delivered =
      repo().aggregate(
        from(l in base_query, where: l.status in ["delivered", "opened", "clicked"]),
        :count
      )

    opened =
      repo().aggregate(from(l in base_query, where: l.status in ["opened", "clicked"]), :count)

    clicked = repo().aggregate(from(l in base_query, where: l.status == "clicked"), :count)
    # The SES and Brevo paths record "hard_bounced" / "soft_bounced", never a
    # bare "bounced"; counting only that one read every bounce rate as 0%.
    bounced =
      repo().aggregate(from(l in base_query, where: l.status in @bounced_statuses), :count)

    %{
      total_sent: total,
      delivered: delivered,
      opened: opened,
      clicked: clicked,
      bounced: bounced,
      delivery_rate: safe_percentage(delivered, total),
      bounce_rate: safe_percentage(bounced, total),
      open_rate: safe_percentage(opened, delivered),
      click_rate: safe_percentage(clicked, opened)
    }
  end

  @doc """
  Gets engagement metrics for analysis.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.get_engagement_metrics(:last_30_days)
      %{avg_open_rate: 24.5, avg_click_rate: 4.2, engagement_trend: :increasing}
  """
  def get_engagement_metrics(period \\ :last_30_days) do
    {start_date, end_date} = get_period_dates(period)

    # Get daily stats for trend analysis
    daily_stats = get_daily_engagement_stats(start_date, end_date)

    total_stats = get_stats_for_period(start_date, end_date)

    %{
      avg_open_rate: safe_percentage(total_stats.opened, total_stats.delivered),
      avg_click_rate: safe_percentage(total_stats.clicked, total_stats.opened),
      bounce_rate: safe_percentage(total_stats.bounced, total_stats.total_sent),
      daily_stats: daily_stats,
      engagement_trend: calculate_engagement_trend(daily_stats)
    }
  end

  @doc """
  Gets daily delivery trend data for charts.

  Returns daily statistics optimized for chart visualization including
  delivery trends and bounce patterns over the specified period.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.get_daily_delivery_trends(:last_7_days)
      %{
        labels: ["2024-09-01", "2024-09-02", ...],
        delivered: [120, 190, 300, ...],
        bounced: [5, 10, 15, ...]
      }
  """
  def get_daily_delivery_trends(period \\ :last_7_days) do
    {start_date, end_date} = get_period_dates(period)

    daily_stats = get_daily_engagement_stats(start_date, end_date)

    %{
      labels:
        Enum.map(daily_stats, fn stat ->
          Date.to_iso8601(stat.date)
        end),
      delivered:
        Enum.map(daily_stats, fn stat ->
          stat.delivered
        end),
      bounced:
        Enum.map(daily_stats, fn stat ->
          stat.bounced
        end),
      total_sent:
        Enum.map(daily_stats, fn stat ->
          stat.total_sent
        end)
    }
  end

  @doc """
  Gets provider-specific performance metrics.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.get_provider_performance(:last_7_days)
      %{"aws_ses" => %{delivered: 98.5, bounced: 1.5}, "smtp" => %{delivered: 95.0, bounced: 5.0}}
  """
  def get_provider_performance(period \\ :last_7_days) do
    {start_date, end_date} = get_period_dates(period)

    from(l in __MODULE__,
      where: l.sent_at >= ^start_date and l.sent_at <= ^end_date,
      group_by: l.provider,
      select: %{
        provider: l.provider,
        total: count(l.uuid),
        delivered:
          count(
            fragment("CASE WHEN ? IN ('delivered', 'opened', 'clicked') THEN 1 END", l.status)
          ),
        bounced:
          count(
            fragment(
              "CASE WHEN ? IN ('bounced', 'hard_bounced', 'soft_bounced') THEN 1 END",
              l.status
            )
          ),
        failed: count(fragment("CASE WHEN ? = 'failed' THEN 1 END", l.status))
      }
    )
    |> repo().all()
    |> Enum.into(%{}, fn stats ->
      {stats.provider,
       %{
         total_sent: stats.total,
         delivery_rate: safe_percentage(stats.delivered, stats.total),
         bounce_rate: safe_percentage(stats.bounced, stats.total),
         failure_rate: safe_percentage(stats.failed, stats.total)
       }}
    end)
  end

  ## --- System Maintenance Functions ---

  @doc """
  Removes emails older than specified number of days (their events go with them:
  the foreign key cascades).

  Deletes in batches of `:batch_size` rows (default 2,000), so a backlog is not
  one statement that holds its locks, and its statement timeout, for the whole
  table. `:max_batches` bounds one call (default: no bound); the nightly
  `RetentionWorker` sets it and leaves the rest for the next night.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.cleanup_old_logs(90)
      {5, nil}  # Deleted 5 records
  """
  def cleanup_old_logs(days_old \\ 90, opts \\ [])

  def cleanup_old_logs(days_old, opts) when is_integer(days_old) and days_old > 0 do
    cutoff_date = UtilsDate.utc_now() |> DateTime.add(-days_old, :day)

    candidates =
      from(l in __MODULE__, where: l.sent_at < ^cutoff_date)
      |> maybe_require_archived(Keyword.get(opts, :require_archived, false))

    in_batches(opts, fn batch_size ->
      batch = from(l in candidates, select: l.uuid, limit: ^batch_size)
      repo().delete_all(from(l in __MODULE__, where: l.uuid in subquery(batch)))
    end)
  end

  # The retention setting is clamped to >= 1 by `Emails.set_retention_days/1`,
  # but it can be written directly through the Settings API as 0 (or a caller
  # can pass 0/negative/non-integer directly). Rather than crash the retention
  # path with a FunctionClauseError, clamp 0/negative integers to the 1-day
  # floor and no-op on non-integers — keeping the `{count, nil}` return shape.
  def cleanup_old_logs(days_old, opts) when is_integer(days_old),
    do: cleanup_old_logs(max(days_old, 1), opts)

  def cleanup_old_logs(_days_old, _opts), do: {0, nil}

  # With S3 archival switched on, retention cleanup and the archival job share
  # a cutoff, and whichever runs first wins. Losing that race deletes rows the
  # operator believed were being shipped to cold storage — silently, because
  # nothing downstream can tell a row that was archived from one that was
  # dropped. So while archival owes a row an upload, cleanup leaves it alone;
  # the next archival pass stamps it, and the pass after that is free to
  # delete it.
  defp maybe_require_archived(query, false), do: query
  defp maybe_require_archived(query, true), do: where(query, [l], not is_nil(l.archived_at))

  @doc """
  Removes the stored full body (`body_full`) of logs older than `days_old` days.

  Despite the name this is not compression: `body_full` is set to `nil` for
  good; `body_preview` is kept. Logs whose status is an error (failed,
  rejected, bounced, complaint) keep their body, since those are the ones an
  operator opens to find out what went wrong.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.compress_old_bodies(30)
      {12, nil}  # 12 stored bodies removed
  """
  def compress_old_bodies(days_old \\ 30, opts \\ [])

  def compress_old_bodies(days_old, opts)
      when is_integer(days_old) and days_old > 0 do
    cutoff_date = UtilsDate.utc_now() |> DateTime.add(-days_old, :day)

    candidates =
      from(l in __MODULE__,
        where: l.sent_at < ^cutoff_date and not is_nil(l.body_full),
        where: l.status not in @error_statuses
      )

    # Batched like cleanup_old_logs/2; the same options.
    in_batches(opts, fn batch_size ->
      batch = from(l in candidates, select: l.uuid, limit: ^batch_size)

      repo().update_all(
        from(l in __MODULE__, where: l.uuid in subquery(batch)),
        set: [body_full: nil]
      )
    end)
  end

  # The same hardening cleanup_old_logs/2 got: `email_compress_body` is clamped
  # by the settings UI but can be written directly through the Settings API as
  # 0 or a negative, and a FunctionClauseError here would fail the nightly
  # RetentionWorker every night and crash the settings page's "Remove Old
  # Bodies Now". Clamp 0/negative integers to the 1-day floor and no-op on
  # non-integers, keeping the `{count, nil}` return shape.
  def compress_old_bodies(days_old, opts) when is_integer(days_old),
    do: compress_old_bodies(max(days_old, 1), opts)

  def compress_old_bodies(_days_old, _opts), do: {0, nil}

  @default_batch_size 2_000

  # Runs `step` (which handles at most `batch_size` rows and returns
  # `{count, _}`) until a batch comes back short or `:max_batches` is reached.
  # Each step selects afresh, so rows handled by the previous one never
  # match again. Returns `{total, nil}`, the shape `delete_all` / `update_all`
  # return.
  defp in_batches(opts, step) do
    batch_size = Keyword.get(opts, :batch_size, @default_batch_size)
    max_batches = Keyword.get(opts, :max_batches, :infinity)
    {in_batches(step, batch_size, max_batches, 0), nil}
  end

  defp in_batches(_step, _batch_size, 0, total), do: total

  defp in_batches(step, batch_size, batches_left, total) do
    {count, _} = step.(batch_size)
    total = total + count

    cond do
      count < batch_size -> total
      batches_left == :infinity -> in_batches(step, batch_size, :infinity, total)
      true -> in_batches(step, batch_size, batches_left - 1, total)
    end
  end

  @doc """
  Gets logs ready for archival to external storage.

  ## Examples

      iex> PhoenixKit.Modules.Emails.Log.get_logs_for_archival(90)
      [%PhoenixKit.Modules.Emails.Log{}, ...]
  """
  def get_logs_for_archival(days_old \\ 90) when is_integer(days_old) and days_old > 0 do
    cutoff_date = UtilsDate.utc_now() |> DateTime.add(-days_old, :day)

    from(l in __MODULE__,
      where: l.sent_at < ^cutoff_date,
      # Already-shipped rows are not candidates. Without this an archival run
      # that is configured to KEEP its rows re-uploads the same messages on
      # every pass, growing the bucket without bound.
      where: is_nil(l.archived_at),
      preload: ^with_events([:events]),
      order_by: [asc: l.sent_at]
    )
    |> repo().all()
  end

  @doc """
  Counts logs past the retention cutoff that archival has not shipped yet.

  Only ever called to explain why retention cleanup deleted nothing — a silent
  hold-back looks exactly like a retention setting that stopped working.
  """
  @spec count_unarchived_past_retention(pos_integer()) :: non_neg_integer()
  def count_unarchived_past_retention(days_old) when is_integer(days_old) and days_old > 0 do
    cutoff_date = UtilsDate.utc_now() |> DateTime.add(-days_old, :day)

    repo().one(
      from(l in __MODULE__,
        where: l.sent_at < ^cutoff_date,
        where: is_nil(l.archived_at),
        select: count(l.uuid)
      )
    ) || 0
  end

  @doc """
  Stamps a batch of logs as archived to `s3_key`.

  Returns `{updated_count, nil}`. Only ever stamps rows that are still
  unstamped, so a retry that overlaps a partially-recorded run cannot
  overwrite the key of an object already written.
  """
  @spec mark_archived([String.t()], String.t(), DateTime.t() | nil) :: {non_neg_integer(), nil}
  def mark_archived(log_uuids, s3_key, archived_at \\ nil)

  def mark_archived([], _s3_key, _archived_at), do: {0, nil}

  def mark_archived(log_uuids, s3_key, archived_at) when is_list(log_uuids) do
    archived_at = archived_at || UtilsDate.utc_now()

    from(l in __MODULE__,
      where: l.uuid in ^log_uuids,
      where: is_nil(l.archived_at)
    )
    |> repo().update_all(set: [archived_at: archived_at, s3_key: s3_key])
  end

  ## --- Private Helper Functions ---

  # Events are preloaded through the query that gives the whole clicked link.
  defp with_events(preloads) do
    Enum.map(List.wrap(preloads), fn
      :events -> {:events, Event.with_full_link_urls()}
      other -> other
    end)
  end

  # Base query with common preloads
  defp base_query do
    from(l in __MODULE__, as: :log)
  end

  # Apply various filters to the query
  defp apply_filters(query, filters) do
    Enum.reduce(filters, query, fn
      {:status, status}, query when is_binary(status) ->
        where(query, [log: l], l.status == ^status)

      {:campaign_id, campaign}, query when is_binary(campaign) ->
        where(query, [log: l], l.campaign_id == ^campaign)

      {:template_name, template}, query when is_binary(template) ->
        where(query, [log: l], l.template_name == ^template)

      {:provider, provider}, query when is_binary(provider) ->
        where(query, [log: l], l.provider == ^provider)

      {:message_tag, message_tag}, query when is_binary(message_tag) ->
        # Filter by message_tags using JSONB operator to check email_type
        where(
          query,
          [log: l],
          fragment("? ->> ? = ?", l.message_tags, "email_type", ^message_tag)
        )

      {:category, category}, query when is_binary(category) ->
        # Filter by category in message_tags JSONB
        where(
          query,
          [log: l],
          fragment("? ->> ? = ?", l.message_tags, "category", ^category)
        )

      {:source_module, source_module}, query when is_binary(source_module) ->
        # The sender records its module in message_tags (templates used to
        # carry one in a database row; that layer is retired).
        where(
          query,
          [log: l],
          fragment("? ->> ? = ?", l.message_tags, "source_module", ^source_module)
        )

      {:from_date, from_date}, query ->
        where(query, [log: l], l.sent_at >= ^from_date)

      {:to_date, to_date}, query ->
        where(query, [log: l], l.sent_at <= ^to_date)

      # When a send failed: `failed_at`, or `inserted_at` for a failed row
      # without one.
      {:failed_since, %DateTime{} = since}, query ->
        where(query, [log: l], coalesce(l.failed_at, l.inserted_at) >= ^since)

      {:recipient, email}, query when is_binary(email) ->
        where(query, [log: l], ilike(l.to, ^"%#{email}%"))

      {:search, search_term}, query when is_binary(search_term) ->
        search_pattern = "%#{search_term}%"

        where(
          query,
          [log: l],
          ilike(l.to, ^search_pattern) or
            ilike(l.subject, ^search_pattern) or
            ilike(l.campaign_id, ^search_pattern)
        )

      {:user_uuid, user_uuid}, query when is_binary(user_uuid) ->
        where(query, [log: l], l.user_uuid == ^user_uuid)

      _other, query ->
        query
    end)
  end

  # Apply pagination
  defp apply_pagination(query, filters) do
    limit = Map.get(filters, :limit, 50)
    offset = Map.get(filters, :offset, 0)

    query
    |> limit(^limit)
    |> offset(^offset)
  end

  # Apply ordering
  defp apply_ordering(query, filters) do
    order_by = Map.get(filters, :order_by, :sent_at)
    order_dir = Map.get(filters, :order_dir, :desc)

    # Stable secondary sort on the PK so rows with equal primary-sort values
    # (e.g. the same status) keep a deterministic order across pages.
    order_by(query, [log: l], [{^order_dir, field(l, ^order_by)}, desc: l.uuid])
  end

  # Put a timestamp into the update map only when it isn't already set on the log,
  # preserving "first opened"/"first clicked" semantics.
  defp put_new_timestamp(changes, _key, existing, _value) when not is_nil(existing), do: changes
  defp put_new_timestamp(changes, key, _existing, value), do: Map.put(changes, key, value)

  # Set queued_at if not provided
  defp maybe_set_queued_at(changeset) do
    case get_field(changeset, :queued_at) do
      nil -> put_change(changeset, :queued_at, UtilsDate.utc_now())
      _ -> changeset
    end
  end

  # The write of a value longer than its column raises, and the email then went
  # out unlogged and untracked. Texts and names are cut, after the checks of
  # their whole value. An id is refused instead: cut short it would never be
  # found again.
  defp fit_columns(changeset) do
    changeset =
      Enum.reduce([:to, :from, :template_name, :campaign_id, :provider], changeset, fn field,
                                                                                       cs ->
        update_change(cs, field, &Utils.cut_to_column/1)
      end)

    changeset
    |> update_change(:subject, &ellipsize/1)
    |> update_change(:locale, &Utils.cut_to_column(&1, 10))
    |> validate_length(:message_id, max: 255, count: :codepoints)
    |> validate_length(:aws_message_id, max: 255, count: :codepoints)
    |> validate_length(:configuration_set, max: 255, count: :codepoints)
  end

  defp ellipsize(subject) do
    case Utils.cut_to_column(subject) do
      ^subject -> subject
      _cut -> Utils.cut_to_column(subject, 254) <> "…"
    end
  end

  # Validate body size for storage efficiency
  defp validate_body_size(changeset) do
    case get_field(changeset, :body_full) do
      nil ->
        changeset

      # 1MB limit
      body when byte_size(body) > 1_000_000 ->
        add_error(changeset, :body_full, "is too large (max 1MB)")

      _ ->
        changeset
    end
  end

  # Calculate safe percentage
  defp safe_percentage(numerator, denominator) when denominator > 0 do
    (numerator / denominator * 100) |> Float.round(1)
  end

  defp safe_percentage(_, _), do: 0.0

  # Get period start/end dates
  defp get_period_dates(:last_7_days) do
    end_date = UtilsDate.utc_now()
    start_date = DateTime.add(end_date, -7, :day)
    {start_date, end_date}
  end

  defp get_period_dates(:last_30_days) do
    end_date = UtilsDate.utc_now()
    start_date = DateTime.add(end_date, -30, :day)
    {start_date, end_date}
  end

  defp get_period_dates(:last_90_days) do
    end_date = UtilsDate.utc_now()
    start_date = DateTime.add(end_date, -90, :day)
    {start_date, end_date}
  end

  defp get_period_dates(:last_24_hours) do
    end_date = UtilsDate.utc_now()
    start_date = DateTime.add(end_date, -1, :day)
    {start_date, end_date}
  end

  defp get_period_dates({:date_range, start_date, end_date})
       when is_struct(start_date, Date) and is_struct(end_date, Date) do
    start_datetime = DateTime.new!(start_date, ~T[00:00:00])
    end_datetime = DateTime.new!(end_date, ~T[23:59:59])
    {start_datetime, end_datetime}
  end

  # Unknown period: default to 30 days instead of CaseClauseError out of the
  # public get_engagement_metrics/1 / get_daily_delivery_trends/1.
  defp get_period_dates(_other), do: get_period_dates(:last_30_days)

  # Get daily engagement statistics for trend analysis
  defp get_daily_engagement_stats(start_date, end_date) do
    from(l in __MODULE__,
      where: l.sent_at >= ^start_date and l.sent_at <= ^end_date,
      group_by: fragment("DATE(?)", l.sent_at),
      order_by: fragment("DATE(?)", l.sent_at),
      select: %{
        date: fragment("DATE(?)", l.sent_at),
        total_sent: count(l.uuid),
        delivered:
          count(
            fragment("CASE WHEN ? IN ('delivered', 'opened', 'clicked') THEN 1 END", l.status)
          ),
        bounced:
          count(
            fragment(
              "CASE WHEN ? IN ('bounced', 'hard_bounced', 'soft_bounced') THEN 1 END",
              l.status
            )
          ),
        opened: count(fragment("CASE WHEN ? IN ('opened', 'clicked') THEN 1 END", l.status)),
        clicked: count(fragment("CASE WHEN ? = 'clicked' THEN 1 END", l.status))
      }
    )
    |> repo().all()
  end

  # Calculate engagement trend
  defp calculate_engagement_trend([]), do: :stable
  defp calculate_engagement_trend(daily_stats) when length(daily_stats) < 3, do: :stable

  defp calculate_engagement_trend(daily_stats) do
    # Simple trend calculation based on first half vs second half
    mid_point = div(length(daily_stats), 2)
    {first_half, second_half} = Enum.split(daily_stats, mid_point)

    first_avg = calculate_average_engagement(first_half)
    second_avg = calculate_average_engagement(second_half)

    diff = second_avg - first_avg

    cond do
      diff > 2.0 -> :increasing
      diff < -2.0 -> :decreasing
      true -> :stable
    end
  end

  # Calculate average engagement rate
  defp calculate_average_engagement(daily_stats) do
    if Enum.empty?(daily_stats) do
      0.0
    else
      total_delivered = Enum.sum(Enum.map(daily_stats, & &1.delivered))
      total_opened = Enum.sum(Enum.map(daily_stats, & &1.opened))
      safe_percentage(total_opened, total_delivered)
    end
  end

  # Gets the configured repository for database operations
  defp repo do
    PhoenixKit.RepoHelper.repo()
  end
end
