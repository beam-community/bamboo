defmodule Bamboo.MailKiteAdapter do
  @moduledoc """
  Sends email using MailKite's JSON API.

  Use this adapter to send emails through MailKite's API. Requires that an API
  key is set in the config.

  ## Example config

      # In config/config.exs, or config.prod.exs, etc.
      config :my_app, MyApp.Mailer,
        adapter: Bamboo.MailKiteAdapter,
        api_key: "my_api_key"
          # or {:system, "MAILKITE_API_KEY"},
          # or {ModuleName, :method_name, []}
        hackney_opts: [
          recv_timeout: :timer.minutes(1)
        ]

      # Define a Mailer. Maybe in lib/my_app/mailer.ex
      defmodule MyApp.Mailer do
        use Bamboo.Mailer, otp_app: :my_app
      end

  The API base URI defaults to `https://api.mailkite.dev`. It can be overridden
  in the adapter config:

      config :my_app, MyApp.Mailer,
        adapter: Bamboo.MailKiteAdapter,
        api_key: "my_api_key",
        base_uri: "https://api.mailkite.dev"

  or globally through the application environment:

      Application.put_env(:bamboo, :mailkite_base_uri, "https://api.mailkite.dev")
  """
  @behaviour Bamboo.Adapter

  import Bamboo.ApiError

  alias Bamboo.AdapterHelper
  alias Bamboo.Email

  @default_base_uri "https://api.mailkite.dev"
  @send_message_path "/v1/send"
  @service_name "MailKite"

  @doc """
  Delivers an email through the MailKite send API.

  Returns `{:ok, response}` on success, where `response` contains the status
  code, headers, and body returned by MailKite. Returns `{:error, error}` with
  a `Bamboo.ApiError` when the API responds with an error status or the request
  fails.
  """
  @spec deliver(Bamboo.Email.t(), map()) :: {:ok, map()} | {:error, Bamboo.Adapter.error()}
  def deliver(%Email{} = email, config) do
    config = handle_config(config)
    api_key = config.api_key
    body = email |> to_mailkite_body() |> Bamboo.json_library().encode!()
    url = send_url(config)

    case :hackney.post(url, headers(api_key), body, AdapterHelper.hackney_opts(config)) do
      {:ok, status, _headers, response} when status > 299 ->
        filtered_params = decode_body(body)

        {:error, build_api_error(@service_name, response, filtered_params)}

      {:ok, status, headers, response} ->
        {:ok, %{status_code: status, headers: headers, body: response}}

      {:error, reason} ->
        {:error, build_api_error(inspect(reason))}
    end
  end

  @doc false
  @spec handle_config(map()) :: map()
  def handle_config(config) do
    config
    |> Map.put(:api_key, get_key(config))
    |> Map.put_new(:base_uri, base_uri())
  end

  @doc false
  @spec supports_attachments?() :: boolean()
  def supports_attachments?, do: true

  defp get_key(config) do
    api_key =
      case Map.get(config, :api_key) do
        {:system, var} -> System.get_env(var)
        {module_name, method_name, args} -> apply(module_name, method_name, args)
        fun when is_function(fun) -> fun.()
        key -> key
      end

    if api_key in [nil, ""] do
      raise_api_key_error(config)
    else
      api_key
    end
  end

  defp raise_api_key_error(config) do
    raise ArgumentError, """
    There was no API key set for the MailKite adapter.

    * Here are the config options that were passed in:

    #{inspect(config)}
    """
  end

  defp base_uri do
    Application.get_env(:bamboo, :mailkite_base_uri) || @default_base_uri
  end

  defp send_url(config) do
    IO.iodata_to_binary([String.trim_trailing(config.base_uri, "/"), @send_message_path])
  end

  defp headers(api_key) do
    [
      {"Accept", "application/json"},
      {"Content-Type", "application/json"},
      {"Authorization", "Bearer #{api_key}"}
    ]
  end

  defp decode_body(body) do
    case Bamboo.json_library().decode(body) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> body
    end
  end

  defp to_mailkite_body(%Email{} = email) do
    %{}
    |> put_from(email)
    |> put_to(email)
    |> put_subject(email)
    |> put_html(email)
    |> put_text(email)
    |> put_cc(email)
    |> put_bcc(email)
    |> put_reply_to(email)
    |> put_headers(email)
    |> put_attachments(email)
  end

  defp put_from(body, %Email{from: from}) do
    Map.put(body, :from, format_address(from))
  end

  defp put_to(body, %Email{to: to}) do
    Map.put(body, :to, format_addresses(to))
  end

  defp put_subject(body, %Email{subject: subject}) when is_binary(subject) do
    Map.put(body, :subject, subject)
  end

  defp put_subject(body, _email), do: body

  defp put_html(body, %Email{html_body: html_body}) when is_binary(html_body) do
    Map.put(body, :html, html_body)
  end

  defp put_html(body, _email), do: body

  defp put_text(body, %Email{text_body: text_body}) when is_binary(text_body) do
    Map.put(body, :text, text_body)
  end

  defp put_text(body, _email), do: body

  defp put_cc(body, %Email{cc: []}), do: body

  defp put_cc(body, %Email{cc: cc}) do
    Map.put(body, :cc, format_addresses(cc))
  end

  defp put_bcc(body, %Email{bcc: []}), do: body

  defp put_bcc(body, %Email{bcc: bcc}) do
    Map.put(body, :bcc, format_addresses(bcc))
  end

  defp put_reply_to(body, %Email{headers: headers}) when is_map(headers) do
    case reply_to_header(headers) do
      nil -> body
      reply_to -> Map.put(body, :replyTo, format_address(reply_to))
    end
  end

  defp put_reply_to(body, _email), do: body

  defp reply_to_header(headers) do
    Enum.find_value(headers, fn {key, value} ->
      if reply_to_key?(key), do: value
    end)
  end

  defp reply_to_key?(key) do
    key |> to_string() |> String.downcase() == "reply-to"
  end

  defp put_headers(body, %Email{headers: headers}) when is_map(headers) do
    headers =
      headers
      |> Enum.reject(fn {key, _value} -> reply_to_key?(key) end)
      |> Map.new(fn {key, value} -> {to_string(key), value} end)

    if map_size(headers) > 0 do
      Map.put(body, :headers, headers)
    else
      body
    end
  end

  defp put_headers(body, _email), do: body

  defp put_attachments(body, %Email{attachments: []}), do: body

  defp put_attachments(body, %Email{attachments: attachments}) do
    transformed =
      attachments
      |> Enum.reverse()
      |> Enum.map(&format_attachment/1)

    Map.put(body, :attachments, transformed)
  end

  defp format_attachment(attachment) do
    %{
      filename: attachment.filename,
      content: Base.encode64(attachment.data),
      contentType: attachment.content_type
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp format_addresses(addresses) do
    Enum.map(addresses, &format_address/1)
  end

  defp format_address({nil, address}), do: address
  defp format_address({"", address}), do: address
  defp format_address({name, address}), do: "#{quote_display_name(to_string(name))} <#{address}>"
  defp format_address(address) when is_binary(address), do: address

  # MailKite parses address strings as RFC 5322 mailbox lists, so display names
  # containing special or control characters need quoting.
  defp quote_display_name(name) do
    if name =~ ~r/[()<>\[\]:;@\\,."\x00-\x1f\x7f]/ do
      escaped =
        name
        |> String.replace(~r/[\x00-\x1f\x7f]+/, " ")
        |> String.replace(~r/["\\]/, "\\\\\\0")

      ~s("#{escaped}")
    else
      name
    end
  end
end
