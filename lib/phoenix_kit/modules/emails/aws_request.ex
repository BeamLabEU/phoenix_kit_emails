defmodule PhoenixKit.Modules.Emails.AwsRequest do
  @moduledoc """
  Runs an ExAws operation (SQS here) with the config of
  `PhoenixKit.AWS.Request`.

  `ExAws.request/2` resolves the endpoint host from the region in ExAws's own
  table and raises for SES regions it lacks (`ap-southeast-5` for SQS, among
  others). `PhoenixKit.AWS.Request.config/2` builds the regional endpoint itself
  for those and leaves a region ExAws knows to ExAws.

  Core's `request/2` is not used, because it raises for a malformed region.
  Building the config is the only step that can refuse a region, so it is the
  only one guarded; signing, the HTTP client and parsing run outside any
  rescue, and their errors are not touched.
  """

  alias PhoenixKit.AWS.Region
  alias PhoenixKit.AWS.Request

  @doc """
  Performs `operation` with `aws_config` (the keyword list the package builds:
  keys and region, or `[]` to let ExAws resolve credentials itself).

  Core raises `ArgumentError` for a region that is not shaped like an AWS one (a
  queue URL can name anything, and so can `config :ex_aws`). When the region in
  use is such a one, whether `aws_config` names it or the app's config does, the
  answer is `{:error, {:invalid_region, region}}`, so one malformed queue is
  logged and skipped like any AWS error and does not take the polling cycle
  down. The tuple, like the log, never carries the config. Any other
  `ArgumentError` is raised as it is.
  """
  @spec request(ExAws.Operation.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def request(operation, aws_config) do
    with {:ok, config} <- config(Map.get(operation, :service), aws_config) do
      ExAws.Operation.perform(operation, config)
    end
  end

  defp config(service, aws_config) do
    {:ok, Request.config(service, aws_config)}
  rescue
    error in ArgumentError ->
      # The region core used: the one `aws_config` names, or else the app's
      # (`config :ex_aws`), which only core knows how to read.
      region = Request.configured_region(service, aws_config)

      if is_binary(region) and not Region.valid?(region),
        do: {:error, {:invalid_region, region}},
        else: reraise(error, __STACKTRACE__)
  end
end
