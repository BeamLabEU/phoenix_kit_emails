defmodule PhoenixKit.Modules.Emails.AwsRequestTest do
  @moduledoc """
  `AwsRequest` builds the config with core's `PhoenixKit.AWS.Request.config/2`
  when core has it, and goes through `ExAws.request/2` when it does not. The
  second is the behaviour of every core before `PhoenixKit.AWS.Request`, and it is
  reached here through the helper's `core_request` argument (and two stub cores in
  test/support), not by removing a module.
  """
  use ExUnit.Case, async: false

  alias PhoenixKit.Modules.Emails.AwsRequest
  alias PhoenixKit.Modules.Emails.Test.OldShapeCore
  alias PhoenixKit.Modules.Emails.Test.RaisingConfigCore
  alias PhoenixKit.Modules.Emails.Test.RequestOnlyCore
  alias PhoenixKitEmails.Test.AwsHttpRecorder

  @access_key "AKIAFAKEFAKEFAKEFAKE"
  @secret "fake-secret-must-not-leak-0123456789"

  # A core that does not have `PhoenixKit.AWS.Request`.
  @no_core_request PhoenixKit.Modules.Emails.AwsRequestTest.NoSuchCoreRequest

  @core_has_request Code.ensure_loaded?(PhoenixKit.AWS.Request) and
                      function_exported?(PhoenixKit.AWS.Request, :config, 2)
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
    @describetag skip: @skip_without_core

    test "from core's config with a well-formed region is raised, not turned into invalid_region" do
      Application.put_env(:ex_aws, :sqs, host: %{"us-east-1" => "sqs.example.test"})
      AwsHttpRecorder.install()

      assert_raise ArgumentError, ~r/map host/, fn ->
        AwsRequest.request(operation("ap-southeast-5"), keys("ap-southeast-5"))
      end

      refute_received {:aws_http, _, _, _, _}
    end
  end

  describe "a core's shape" do
    test "request/2 of the old (operation, service, opts) shape is never called: config/2 is" do
      AwsHttpRecorder.install()

      assert {:ok, _} =
               AwsRequest.request(operation("eu-central-1"), keys("eu-central-1"), OldShapeCore)

      {url, authorization} = recorded()
      assert String.starts_with?(url, "https://sqs.eu-central-1.amazonaws.com")
      assert authorization =~ "/eu-central-1/sqs/aws4_request"
    end

    test "an ArgumentError of the HTTP client, after the config is built, is raised as it is" do
      AwsHttpRecorder.install(fn _request -> raise ArgumentError, "client failure" end)

      assert_raise ArgumentError, ~r/client failure/, fn ->
        AwsRequest.request(operation("eu-central-1"), keys("eu-central-1"), OldShapeCore)
      end
    end

    test "a core with request/2 and no config/2 takes the fallback" do
      AwsHttpRecorder.install()

      assert {:ok, _} =
               AwsRequest.request(
                 operation("eu-central-1"),
                 keys("eu-central-1"),
                 RequestOnlyCore
               )

      {url, _authorization} = recorded()
      assert String.starts_with?(url, "https://sqs.eu-central-1.amazonaws.com")
    end
  end

  describe "the detection of a core's config/2" do
    @describetag skip: @skip_without_core

    # The answer is remembered per core module. The test cannot control which of
    # them is asked first in a run, so it asks in both orders itself; it still
    # fails if the cache key drops the module.
    test "is kept per module, in either order" do
      AwsHttpRecorder.install()
      op = operation("ap-southeast-5")
      cfg = keys("ap-southeast-5")

      # A core that has no config/2 first: the real core still builds the config.
      assert {:ok, _} =
               AwsRequest.request(
                 operation("eu-central-1"),
                 keys("eu-central-1"),
                 RequestOnlyCore
               )

      assert {:ok, _} = AwsRequest.request(op, cfg)
      {url, _} = recorded()
      assert String.starts_with?(url, "https://sqs.eu-central-1.amazonaws.com")
      {url, _} = recorded()
      assert String.starts_with?(url, "https://sqs.ap-southeast-5.amazonaws.com")

      # The real core first (above), then a stub: it is still judged on its own.
      assert {:ok, _} =
               AwsRequest.request(
                 operation("eu-central-1"),
                 keys("eu-central-1"),
                 RequestOnlyCore
               )

      assert {:ok, _} = AwsRequest.request(op, cfg)

      assert {:ok, _} =
               AwsRequest.request(operation("eu-central-1"), keys("eu-central-1"), OldShapeCore)

      assert {:ok, _} = AwsRequest.request(op, cfg)
    end

    test "a malformed region named only by the app is an error tuple, with nothing sent" do
      Application.put_env(:ex_aws, :region, "bogus")
      AwsHttpRecorder.install()

      assert {:error, {:invalid_region, "bogus"}} = AwsRequest.request(operation("bogus"), [])
      refute_received {:aws_http, _, _, _, _}
    end

    test "a region ExAws lacks, named by the app and with no keys in the config, reaches its endpoint" do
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

  describe "a core's config/2 that fails with something else" do
    test "is raised as it is, with nothing sent" do
      AwsHttpRecorder.install()

      assert_raise RuntimeError, "config exploded", fn ->
        AwsRequest.request(operation("eu-central-1"), keys("eu-central-1"), RaisingConfigCore)
      end

      refute_received {:aws_http, _, _, _, _}
    end
  end

  describe "an error answer" do
    test "carries no key, whichever way the request went" do
      AwsHttpRecorder.install(fn _request ->
        {403, ~s({"__type":"AccessDeniedException","message":"no"})}
      end)

      for core <- [PhoenixKit.AWS.Request, @no_core_request, OldShapeCore] do
        result = AwsRequest.request(operation("eu-central-1"), keys("eu-central-1"), core)

        assert {:error, {"AccessDeniedException", _}} = result
        refute inspect(result) =~ @secret
        refute inspect(result) =~ @access_key
      end
    end
  end

  defp credential_scope(authorization) do
    [_, scope] = Regex.run(~r/Credential=([^,]+),/, authorization)
    scope |> String.split("/") |> List.delete_at(1)
  end
end
