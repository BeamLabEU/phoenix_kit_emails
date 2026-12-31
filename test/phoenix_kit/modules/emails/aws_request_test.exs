defmodule PhoenixKit.Modules.Emails.AwsRequestTest do
  @moduledoc """
  `AwsRequest` builds the config with core's `PhoenixKit.AWS.Request.config/2`
  and performs the operation with it. A malformed region is an error tuple;
  every other failure reaches the caller as it is.
  """
  use ExUnit.Case, async: false

  alias PhoenixKit.Modules.Emails.AwsRequest
  alias PhoenixKitEmails.Test.AwsHttpRecorder
  alias PhoenixKitEmails.Test.ExAwsEnv

  @access_key "AKIATEST"
  @secret "fake-secret-must-not-leak-0123456789"

  setup do
    ExAwsEnv.preserve()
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

  describe "a well-formed region" do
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
      Application.put_env(:ex_aws, :access_key_id, "AKIAAPP")
      Application.put_env(:ex_aws, :secret_access_key, "app-level-secret-must-not-leak")
      AwsHttpRecorder.install()

      assert {:ok, _} = AwsRequest.request(operation("eu-central-1"), [])
      {url, authorization} = recorded()

      assert {:ok, _} = ExAws.request(operation("eu-central-1"), [])
      {ex_aws_url, ex_aws_authorization} = recorded()

      assert authorization =~ "Credential=AKIAAPP/"
      assert url == ex_aws_url
      assert credential_scope(authorization) == credential_scope(ex_aws_authorization)
    end
  end

  describe "a region that is not shaped like one" do
    test "is an error tuple naming the region, and nothing is sent" do
      AwsHttpRecorder.install()

      assert {:error, {:invalid_region, "foo"}} =
               AwsRequest.request(operation("foo"), keys("foo"))

      refute_received {:aws_http, _, _, _, _}
    end

    test "is raised as it is when no region is named in the config (the legacy path)" do
      # `[]` leaves the region to ExAws; a map host that core refuses makes core
      # raise, and there is no region to blame.
      Application.put_env(:ex_aws, :region, "ap-southeast-5")
      Application.put_env(:ex_aws, :sqs, host: %{"us-east-1" => "sqs.example.test"})
      AwsHttpRecorder.install()

      assert_raise ArgumentError, ~r/map host/, fn ->
        AwsRequest.request(operation("ap-southeast-5"), [])
      end
    end
  end

  describe "an ArgumentError that is not about the region" do
    test "from core's config with a well-formed region is raised, not turned into invalid_region" do
      Application.put_env(:ex_aws, :sqs, host: %{"us-east-1" => "sqs.example.test"})
      AwsHttpRecorder.install()

      assert_raise ArgumentError, ~r/map host/, fn ->
        AwsRequest.request(operation("ap-southeast-5"), keys("ap-southeast-5"))
      end

      refute_received {:aws_http, _, _, _, _}
    end
  end

  describe "an error of the HTTP client" do
    test "an ArgumentError after the config is built is raised as it is" do
      AwsHttpRecorder.install(fn _request -> raise ArgumentError, "client failure" end)

      assert_raise ArgumentError, ~r/client failure/, fn ->
        AwsRequest.request(operation("eu-central-1"), keys("eu-central-1"))
      end
    end
  end

  describe "a region named only by the app's config" do
    test "that is malformed is an error tuple, with nothing sent" do
      Application.put_env(:ex_aws, :region, "bogus")
      AwsHttpRecorder.install()

      assert {:error, {:invalid_region, "bogus"}} = AwsRequest.request(operation("bogus"), [])
      refute_received {:aws_http, _, _, _, _}
    end

    test "that ExAws lacks, with no keys in the config, reaches its endpoint" do
      Application.put_env(:ex_aws, :region, "ap-southeast-5")
      Application.put_env(:ex_aws, :access_key_id, @access_key)
      Application.put_env(:ex_aws, :secret_access_key, @secret)
      AwsHttpRecorder.install()

      assert {:ok, _} = AwsRequest.request(operation("ap-southeast-5"), [])

      {url, authorization} = recorded()
      assert String.starts_with?(url, "https://sqs.ap-southeast-5.amazonaws.com")
      assert authorization =~ "Credential=#{@access_key}/"
      assert authorization =~ "/ap-southeast-5/sqs/aws4_request"
    end
  end

  describe "an error answer" do
    test "carries no key" do
      AwsHttpRecorder.install(fn _request ->
        {403, ~s({"__type":"AccessDeniedException","message":"no"})}
      end)

      result = AwsRequest.request(operation("eu-central-1"), keys("eu-central-1"))

      assert {:error, {"AccessDeniedException", _}} = result
      refute inspect(result) =~ @secret
      refute inspect(result) =~ @access_key
    end
  end

  defp credential_scope(authorization) do
    [_, scope] = Regex.run(~r/Credential=([^,]+),/, authorization)
    scope |> String.split("/") |> List.delete_at(1)
  end
end
