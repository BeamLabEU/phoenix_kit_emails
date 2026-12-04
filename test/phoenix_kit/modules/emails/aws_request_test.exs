defmodule PhoenixKit.Modules.Emails.AwsRequestTest do
  @moduledoc """
  `AwsRequest` sends an operation through core's `PhoenixKit.AWS.Request` when core
  has it, and through `ExAws.request/2` when it does not. The second is the
  behaviour of every core before `PhoenixKit.AWS.Request`, and it is reached
  here through the helper's `core_request` argument, not by removing a module.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Modules.Emails.AwsRequest
  alias PhoenixKitEmails.Test.AwsHttpRecorder

  @access_key "AKIAFAKEFAKEFAKEFAKE"
  @secret "fake-secret-must-not-leak-0123456789"

  # A core that does not have `PhoenixKit.AWS.Request`.
  @no_core_request PhoenixKit.Modules.Emails.AwsRequestTest.NoSuchCoreRequest

  @core_has_request Code.ensure_loaded?(PhoenixKit.AWS.Request) and
                      function_exported?(PhoenixKit.AWS.Request, :request, 2)
  @skip_without_core if @core_has_request, do: false, else: "core has no PhoenixKit.AWS.Request"

  setup do
    settings = Application.get_all_env(:ex_aws)

    on_exit(fn ->
      for {key, _value} <- Application.get_all_env(:ex_aws),
          do: Application.delete_env(:ex_aws, key)

      for {key, value} <- settings, do: Application.put_env(:ex_aws, key, value)
    end)
  end

  defp operation(region) do
    ExAws.SQS.receive_message("https://sqs.#{region}.amazonaws.com/123456789012/queue")
  end

  defp keys(region), do: [access_key_id: @access_key, secret_access_key: @secret, region: region]

  defp recorded do
    assert_received {:aws_http, :post, url, headers, _body}

    {_, authorization} =
      Enum.find(headers, fn {name, _} -> String.downcase(name) == "authorization" end)

    {url, authorization}
  end

  describe "with core's PhoenixKit.AWS.Request" do
    @describetag skip: @skip_without_core

    test "a region ExAws lacks reaches its own SQS endpoint, signed for it" do
      AwsHttpRecorder.install()

      assert {:ok, _} = AwsRequest.request(operation("ap-southeast-5"), keys("ap-southeast-5"))

      {url, authorization} = recorded()
      assert String.starts_with?(url, "https://sqs.ap-southeast-5.amazonaws.com")
      assert authorization =~ "Credential=#{@access_key}/"
      assert authorization =~ "/ap-southeast-5/sqs/aws4_request"
    end

    test "a region ExAws knows is unchanged" do
      AwsHttpRecorder.install()

      assert {:ok, _} = AwsRequest.request(operation("eu-central-1"), keys("eu-central-1"))

      {url, authorization} = recorded()
      assert String.starts_with?(url, "https://sqs.eu-central-1.amazonaws.com")
      assert authorization =~ "/eu-central-1/sqs/aws4_request"
    end

    test "with no keys named, ExAws resolves them itself, as before" do
      Application.put_env(:ex_aws, :access_key_id, "AKIAAPPAPPAPPAPPAPPP")
      Application.put_env(:ex_aws, :secret_access_key, "app-level-secret-must-not-leak")
      AwsHttpRecorder.install()

      assert {:ok, _} = AwsRequest.request(operation("eu-central-1"), [])
      {url, authorization} = recorded()

      assert {:ok, _} = AwsRequest.request(operation("eu-central-1"), [], @no_core_request)
      {fallback_url, fallback_authorization} = recorded()

      assert authorization =~ "Credential=AKIAAPPAPPAPPAPPAPPP/"
      assert url == fallback_url
      assert credential_scope(authorization) == credential_scope(fallback_authorization)
    end
  end

  describe "without it (an older core)" do
    test "behaves as ExAws.request/2 does" do
      AwsHttpRecorder.install()

      assert {:ok, _} =
               AwsRequest.request(
                 operation("eu-central-1"),
                 keys("eu-central-1"),
                 @no_core_request
               )

      {url, authorization} = recorded()
      assert String.starts_with?(url, "https://sqs.eu-central-1.amazonaws.com")
      assert authorization =~ "/eu-central-1/sqs/aws4_request"
    end

    test "still refuses a region ExAws lacks, as it always did" do
      # Tripwire: this pins ExAws 2.8's gap, the reason the helper exists. When
      # ExAws closes it, delete this test.
      AwsHttpRecorder.install()

      assert_raise RuntimeError, ~r/sqs not supported in region ap-southeast-5/, fn ->
        AwsRequest.request(operation("ap-southeast-5"), keys("ap-southeast-5"), @no_core_request)
      end

      refute_received {:aws_http, _, _, _, _}
    end
  end

  describe "a region that is not shaped like one" do
    @describetag skip: @skip_without_core

    test "is an error tuple naming the region, and nothing is sent" do
      AwsHttpRecorder.install()

      assert {:error, {:invalid_region, "foo"}} =
               AwsRequest.request(operation("foo"), keys("foo"))

      refute_received {:aws_http, _, _, _, _}
    end

    test "carries no key in the result or the log" do
      AwsHttpRecorder.install()

      log =
        capture_log(fn ->
          result = AwsRequest.request(operation("foo"), keys("foo"))
          refute inspect(result) =~ @secret
          refute inspect(result) =~ @access_key
        end)

      refute log =~ @secret
    end
  end

  describe "secrets" do
    test "a refused request puts no key in the result or the log" do
      AwsHttpRecorder.install(fn _request ->
        {403, ~s({"__type":"AccessDeniedException","message":"no"})}
      end)

      for core <- [PhoenixKit.AWS.Request, @no_core_request] do
        log =
          capture_log(fn ->
            result = AwsRequest.request(operation("eu-central-1"), keys("eu-central-1"), core)
            assert {:error, _} = result
            refute inspect(result) =~ @secret
            refute inspect(result) =~ @access_key
          end)

        refute log =~ @secret
      end
    end
  end

  defp credential_scope(authorization) do
    [_, scope] = Regex.run(~r/Credential=([^,]+),/, authorization)
    scope |> String.split("/") |> List.delete_at(1)
  end
end
