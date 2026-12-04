defmodule PhoenixKit.Modules.Emails.AwsRequest do
  @moduledoc """
  Runs an ExAws operation (SQS here) through `PhoenixKit.AWS.Request` when core
  has it, and through `ExAws.request/2` when it does not.

  `ExAws.request/2` resolves the endpoint host from the region in ExAws's own
  table and raises for SES regions it lacks (`ap-southeast-5` for SQS, among
  others). `PhoenixKit.AWS.Request` builds the regional endpoint itself for
  those and leaves a region ExAws knows to ExAws. Core added it after the
  oldest core this package supports, so the call goes through a module name held
  in a variable: no compile warning and no dialyzer unknown-function warning
  against a core without it.

  The fallback is exactly `ExAws.request/2`. It can go once the core
  requirement of this package is a release that has `PhoenixKit.AWS.Request`.
  """

  @core_request PhoenixKit.AWS.Request

  @doc """
  Performs `operation` with `aws_config` (the keyword list the package builds:
  keys and region, or `[]` to let ExAws resolve credentials itself).

  Core raises `ArgumentError` for a region that is not shaped like an AWS one
  (a queue URL can name anything). That is answered here as
  `{:error, {:invalid_region, region}}`, `region` being the one in `aws_config`
  or `nil`, so one malformed queue is logged and skipped like any AWS error and
  does not take the polling cycle down. Neither the error nor the log carries
  the config, keys included.

  `core_request` names the module that provides `request/2`; it is a seam for
  tests, and a module that is not loaded takes the fallback.
  """
  @spec request(ExAws.Operation.t(), keyword(), module()) ::
          {:ok, term()} | {:error, term()}
  def request(operation, aws_config, core_request \\ @core_request) do
    if Code.ensure_loaded?(core_request) and function_exported?(core_request, :request, 2) do
      core_request(core_request, operation, aws_config)
    else
      ExAws.request(operation, aws_config)
    end
  end

  defp core_request(core_request, operation, aws_config) do
    core_request.request(operation, aws_config)
  rescue
    ArgumentError -> {:error, {:invalid_region, Keyword.get(aws_config, :region)}}
  end
end
