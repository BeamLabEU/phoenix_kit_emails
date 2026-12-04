defmodule PhoenixKit.Modules.Emails.AwsRequest do
  @moduledoc """
  Runs an ExAws operation (SQS here) with the config of
  `PhoenixKit.AWS.Request` when core has it, and through `ExAws.request/2` when
  it does not.

  `ExAws.request/2` resolves the endpoint host from the region in ExAws's own
  table and raises for SES regions it lacks (`ap-southeast-5` for SQS, among
  others). `PhoenixKit.AWS.Request.config/2` builds the regional endpoint itself
  for those and leaves a region ExAws knows to ExAws. Core added it after the
  oldest core this package supports, so it is called through a module name held
  in a variable: no compile warning and no dialyzer unknown-function warning
  against a core without it.

  Only `config/2` is relied on: it has the same meaning in every core that has
  the module, while `request` has changed shape (`request/2`, and `request/3`
  with a service). Building the config is the only step that can
  refuse a region, so it is the only one guarded; signing, the HTTP client and
  parsing run outside any rescue, and their errors are not touched.

  The fallback is exactly `ExAws.request/2`. It can go once the core
  requirement of this package is a release that has `PhoenixKit.AWS.Request`.
  """

  @core_request PhoenixKit.AWS.Request
  # Built at run time, not written as a literal module: a literal remote call
  # is an unknown function to the compiler and to dialyzer against a core
  # without it.
  @core_region_parts [:PhoenixKit, :AWS, :Region]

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
  def request(operation, aws_config), do: request(operation, aws_config, @core_request)

  @doc false
  # The module that provides `config/2` is an argument so that tests can stand
  # in for a core, with or without it.
  def request(operation, aws_config, core_request) do
    if core_config?(core_request) do
      case core_config(core_request, operation, aws_config) do
        {:ok, config} -> ExAws.Operation.perform(operation, config)
        {:error, _reason} = error -> error
      end
    else
      ExAws.request(operation, aws_config)
    end
  end

  defp core_config(core_request, operation, aws_config) do
    {:ok, core_request.config(Map.get(operation, :service), aws_config)}
  rescue
    error in ArgumentError ->
      region = effective_region(core_request, Map.get(operation, :service), aws_config)

      if malformed_region?(region) do
        {:error, {:invalid_region, region}}
      else
        reraise error, __STACKTRACE__
      end
  end

  # The region core used: the one `aws_config` names, or else the app's
  # (`config :ex_aws`), which only core knows how to read. Core's own reader
  # when it has one; otherwise what `aws_config` names.
  defp effective_region(core_request, service, aws_config) do
    if available?({:configured_region, core_request}, :configured_region, 2) do
      core_request.configured_region(service, aws_config)
    else
      Keyword.get(aws_config, :region)
    end
  end

  # Judged by core's own predicate. Without it (or without any region, from
  # `aws_config` or the app's config) nothing is called malformed and the error
  # is not ours to turn into a tuple.
  defp malformed_region?(region) when is_binary(region) do
    core_region = Module.concat(@core_region_parts)
    available?({:region, core_region}, :valid?, 1) and not core_region.valid?(region)
  end

  defp malformed_region?(_region), do: false

  defp core_config?(core_request), do: available?({:config, core_request}, :config, 2)

  # Whether `module` has `function/arity`, asked once per node: the answer does
  # not change while the node runs.
  defp available?({_kind, module} = key, function, arity) do
    key = {__MODULE__, key}

    case :persistent_term.get(key, :unknown) do
      :unknown ->
        answer = Code.ensure_loaded?(module) and function_exported?(module, function, arity)
        :persistent_term.put(key, answer)
        answer

      answer ->
        answer
    end
  end
end
