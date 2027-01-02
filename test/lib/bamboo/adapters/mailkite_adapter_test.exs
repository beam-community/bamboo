defmodule Bamboo.MailKiteAdapterTest do
  # Mutates the application and system environment.
  use ExUnit.Case, async: false

  alias Bamboo.Email
  alias Bamboo.MailKiteAdapter

  @good_api_key "123_abc"
  @config %{adapter: MailKiteAdapter, api_key: @good_api_key}
  @config_with_bad_key %{adapter: MailKiteAdapter, api_key: nil}
  @config_with_env_var_key %{adapter: MailKiteAdapter, api_key: {:system, "MAILKITE_API"}}
  @config_with_tuple_key %{
    adapter: MailKiteAdapter,
    api_key: {Bamboo.MailKiteAdapterTest, :mailkite_secret, []}
  }
  @config_with_function_key %{
    adapter: MailKiteAdapter,
    api_key: &Bamboo.MailKiteAdapterTest.mailkite_secret/0
  }

  defmodule FakeMailKite do
    use Plug.Router

    alias Plug.Cowboy

    plug(
      Plug.Parsers,
      parsers: [:urlencoded, :multipart, :json],
      pass: ["*/*"],
      json_decoder: Jason
    )

    plug(:match)
    plug(:dispatch)

    def start_server(parent) do
      Agent.start_link(fn -> Map.new() end, name: __MODULE__)
      Agent.update(__MODULE__, &Map.put(&1, :parent, parent))
      port = get_free_port()
      Application.put_env(:bamboo, :mailkite_base_uri, "http://localhost:#{port}")
      Cowboy.http(__MODULE__, [], port: port, ref: __MODULE__)
    end

    defp get_free_port do
      {:ok, socket} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(socket)
      :gen_tcp.close(socket)
      port
    end

    def shutdown do
      Cowboy.shutdown(__MODULE__)
    end

    post "/v1/send" do
      conn =
        case conn.params["from"] do
          "INVALID_EMAIL" ->
            send_resp(conn, 422, ~s({"error":"Invalid from address"}))

          _ ->
            send_resp(conn, 200, ~s({"id":"msg_123","status":"sent"}))
        end

      send_to_parent(conn)
    end

    defp send_to_parent(conn) do
      parent = Agent.get(__MODULE__, fn set -> Map.get(set, :parent) end)
      send(parent, {:fake_mailkite, conn})
      conn
    end
  end

  @doc """
  Referenced in `Bamboo.MailKiteAdapterTest` to test tuple and function config values.
  """
  def mailkite_secret, do: @good_api_key

  setup do
    previous_base_uri = Application.get_env(:bamboo, :mailkite_base_uri)
    FakeMailKite.start_server(self())

    on_exit(fn ->
      FakeMailKite.shutdown()
      restore_base_uri(previous_base_uri)
    end)

    :ok
  end

  defp restore_base_uri(nil), do: Application.delete_env(:bamboo, :mailkite_base_uri)
  defp restore_base_uri(value), do: Application.put_env(:bamboo, :mailkite_base_uri, value)

  describe "API key section" do
    test "raises if the api key is nil" do
      assert_raise ArgumentError, ~r/no API key set/, fn ->
        [from: "foo@bar.com"] |> new_email() |> MailKiteAdapter.deliver(@config_with_bad_key)
      end

      assert_raise ArgumentError, ~r/no API key set/, fn ->
        MailKiteAdapter.handle_config(%{})
      end
    end

    test "can have a tuple resolution" do
      config = MailKiteAdapter.handle_config(@config_with_tuple_key)
      assert config[:api_key] == @good_api_key
    end

    test "can have an anonymous function resolution" do
      config = MailKiteAdapter.handle_config(@config_with_function_key)
      assert config[:api_key] == @good_api_key
    end

    test "can read the api key from an ENV var" do
      System.put_env("MAILKITE_API", @good_api_key)
      on_exit(fn -> System.delete_env("MAILKITE_API") end)

      config = MailKiteAdapter.handle_config(@config_with_env_var_key)

      assert config[:api_key] == @good_api_key
    end

    test "raises if an invalid ENV var is used for the API key" do
      System.delete_env("MAILKITE_API")

      assert_raise ArgumentError, ~r/no API key set/, fn ->
        [from: "foo@bar.com"] |> new_email() |> MailKiteAdapter.deliver(@config_with_env_var_key)
      end

      assert_raise ArgumentError, ~r/no API key set/, fn ->
        MailKiteAdapter.handle_config(@config_with_env_var_key)
      end
    end
  end

  test "deliver/2 returns an {:ok, response}" do
    {:ok, response} = MailKiteAdapter.deliver(new_email(), @config)

    assert %{status_code: 200, headers: _, body: ~s({"id":"msg_123","status":"sent"})} = response
  end

  test "deliver/2 sends to the right url with bearer auth" do
    MailKiteAdapter.deliver(new_email(), @config)

    assert_receive {:fake_mailkite, %{request_path: request_path, req_headers: headers}}

    assert request_path == "/v1/send"
    assert Enum.member?(headers, {"authorization", "Bearer #{@good_api_key}"})
    assert Enum.member?(headers, {"content-type", "application/json"})
    assert Enum.member?(headers, {"accept", "application/json"})
  end

  test "deliver/2 uses base_uri from config" do
    base_uri = Application.get_env(:bamboo, :mailkite_base_uri)
    port = base_uri |> URI.parse() |> Map.fetch!(:port)

    MailKiteAdapter.deliver(new_email(), Map.put(@config, :base_uri, "http://localhost:#{port}/"))

    assert_receive {:fake_mailkite, %{request_path: "/v1/send", params: %{"from" => from}}}
    assert from == "foo@bar.com"
  end

  test "deliver/2 sends from, subject, text, html, headers and attachment" do
    email =
      [from: {"From", "from@foo.com"}, subject: "My Subject", text_body: "TEXT BODY", html_body: "HTML BODY"]
      |> new_email()
      |> Email.put_header("X-Custom-Header", "custom value")
      |> Email.put_attachment(Path.join(__DIR__, "../../../support/attachment.txt"))

    MailKiteAdapter.deliver(email, @config)

    assert MailKiteAdapter.supports_attachments?()
    assert_receive {:fake_mailkite, %{params: params}}

    assert params["from"] == "From <from@foo.com>"
    assert params["to"] == ["foo@bar.com"]
    assert params["subject"] == "My Subject"
    assert params["text"] == "TEXT BODY"
    assert params["html"] == "HTML BODY"
    assert params["headers"] == %{"X-Custom-Header" => "custom value"}

    assert params["attachments"] == [
             %{
               "filename" => "attachment.txt",
               "content" => "VGVzdCBBdHRhY2htZW50Cg==",
               "contentType" => "text/plain"
             }
           ]
  end

  test "deliver/2 formats recipients, cc, bcc and reply-to" do
    email =
      new_email(
        to: [{"To", "to@bar.com"}, {nil, "noname@bar.com"}],
        cc: [{"CC", "cc@bar.com"}],
        bcc: [{"BCC", "bcc@bar.com"}],
        headers: %{"Reply-To" => {"Foo Bar", "foo@bar.com"}, "X-Other" => "other"}
      )

    MailKiteAdapter.deliver(email, @config)

    assert_receive {:fake_mailkite, %{params: params}}

    assert params["to"] == ["To <to@bar.com>", "noname@bar.com"]
    assert params["cc"] == ["CC <cc@bar.com>"]
    assert params["bcc"] == ["BCC <bcc@bar.com>"]
    assert params["replyTo"] == "Foo Bar <foo@bar.com>"
    assert params["headers"] == %{"X-Other" => "other"}
  end

  test "deliver/2 formats reply-to from lowercase header" do
    email = new_email(headers: %{"reply-to" => "reply@foo.com"})

    MailKiteAdapter.deliver(email, @config)

    assert_receive {:fake_mailkite, %{params: params}}
    assert params["replyTo"] == "reply@foo.com"
    refute Map.has_key?(params, "headers")
  end

  test "deliver/2 omits optional fields when empty" do
    email = new_email(from: "foo@bar.com")

    MailKiteAdapter.deliver(email, @config)

    assert_receive {:fake_mailkite, %{params: params}}

    refute Map.has_key?(params, "subject")
    refute Map.has_key?(params, "text")
    refute Map.has_key?(params, "html")
    refute Map.has_key?(params, "cc")
    refute Map.has_key?(params, "bcc")
    refute Map.has_key?(params, "replyTo")
    refute Map.has_key?(params, "headers")
    refute Map.has_key?(params, "attachments")
  end

  test "deliver/2 returns an API error when the response is not a success" do
    email = new_email(from: "INVALID_EMAIL")

    {:error, error} = MailKiteAdapter.deliver(email, @config)

    assert %Bamboo.ApiError{} = error
    assert error.message =~ "MailKite API"
    assert error.message =~ "Invalid from address"
    refute error.message =~ @good_api_key
  end

  defp new_email(attrs \\ []) do
    [from: "foo@bar.com", to: ["foo@bar.com"]]
    |> Keyword.merge(attrs)
    |> Email.new_email()
    |> Bamboo.Mailer.normalize_addresses()
  end
end
