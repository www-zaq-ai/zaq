defmodule Zaq.Channels.MessageFormatter do
  @moduledoc """
  Channel-aware outbound message formatting at the Channels API boundary.

  This module is a Channels concern and is applied by `Zaq.Channels.Api` before
  delegating to provider bridges (`send_reply/2`, `upsert_message/3`).

  Source message bodies are expected to be markdown. Per-provider output format
  is configured under `config :zaq, :channels` with `:message_format`:

      config :zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge},
        email: %{bridge: Zaq.Channels.EmailBridge, message_format: :html},
        web: %{bridge: Zaq.Channels.WebBridge, message_format: :plain_text}
      }

  Supported values:

  - `nil` / unset / `:markdown`: source markdown is passed through and stamped
  - `:none`: no transformation and no format stamp
  - `:plain_text`: markdown -> html (`MDEx`) -> plain text
  - `:html`: markdown -> html (`MDEx`)

  Notes:

  - Sanitization is intentionally not applied in this module for now.
  - If channel HTML sanitization is needed, add it in this formatter's markdown
    to HTML step so all channel bridges stay aligned.

  On formatting errors, the original body is kept unchanged.

  `format_outgoing/1` is the canonical public entrypoint. `format_outgoing/2`
  accepts dependency overrides for isolated tests.
  """

  alias Zaq.Channels.{Bridge, PeoplePortalUrl, WebBridge}
  alias Zaq.Engine.Messages.Outgoing
  alias Zaq.Utils.HtmlUtils

  @doc "Formats a terminal reply, preserving saved web answers so they match restored history."
  @spec format_reply(Outgoing.t(), module()) :: Outgoing.t()
  def format_reply(
        %Outgoing{metadata: %{error: false, persisted_assistant_message_id: id}} = outgoing,
        WebBridge
      )
      when is_binary(id) and id != "",
      do: outgoing

  def format_reply(%Outgoing{} = outgoing, _bridge), do: format_outgoing(outgoing)

  @doc """
  Formats an outbound message body according to provider `:message_format`
  channel config while preserving all routing and metadata fields.
  """
  @spec format_outgoing(Outgoing.t(), keyword()) :: Outgoing.t()
  def format_outgoing(%Outgoing{} = outgoing, opts \\ []) do
    provider_config = provider_channel_config(outgoing.provider)
    format = provider_message_format(provider_config)
    formatter = provider_message_formatter(provider_config)
    metadata = ensure_metadata_map(outgoing.metadata)
    people_portal_url_module = Keyword.get(opts, :people_portal_url_module, PeoplePortalUrl)

    body =
      case outgoing.body do
        text when is_binary(text) ->
          text
          |> maybe_append_personal_credentials_link(metadata, people_portal_url_module)
          |> format_text(format, formatter)

        other ->
          other
      end

    body = maybe_append_budget_exceeded_link(body, outgoing)

    %{outgoing | body: body, metadata: put_format_metadata(metadata, format)}
  end

  defp maybe_append_personal_credentials_link(
         body,
         %{error_recovery: :personal_credentials},
         people_portal_url_module
       ) do
    case people_portal_url_module.credentials() do
      url when is_binary(url) ->
        body <> "\n\nManage your personal AI credentials: <#{url}>"

      _ ->
        body <>
          "\n\nThe People portal link is unavailable. Ask an administrator to configure the global base URL."
    end
  end

  defp maybe_append_personal_credentials_link(body, _metadata, _module), do: body

  # Web bridge renders budget exceeded via BO component — no link needed.
  # All other channels get a plain-text URL appended after format conversion
  # so the link survives plain-text and HTML stripping.
  defp maybe_append_budget_exceeded_link(body, %Outgoing{provider: provider})
       when provider in [:web, "web"],
       do: body

  defp maybe_append_budget_exceeded_link(body, %Outgoing{} = outgoing) do
    with :budget_exceeded <- outgoing.metadata[:error_type],
         portal_url when is_binary(portal_url) <- Application.get_env(:zaq, :user_portal_base_url) do
      body <> "\nTop up your wallet: #{portal_url}"
    else
      _ -> body
    end
  end

  # Providers are normalised through `Bridge.provider_to_bridge_key/1` for both
  # atoms and strings. Sub-providers such as `:"email:imap"` are not config keys
  # in their own right — they map back onto `:email`. Using the raw provider as
  # the key made IMAP replies miss `:message_format` and ship as raw markdown.
  defp provider_channel_config(provider) do
    Application.get_env(:zaq, :channels, %{})
    |> Map.get(Bridge.provider_to_bridge_key(provider), %{})
  end

  # `:markdown` is the default when a channel omits `:message_format` or sets it to
  # nil: source bodies are already markdown and every chat adapter can render it. A
  # channel opts out of formatting explicitly with `message_format: :none`, which
  # normalizes back to `nil` and ships the body without a format stamp.
  defp provider_message_format(provider_config) when is_map(provider_config),
    do: provider_config |> Map.get(:message_format, :markdown) |> normalize_format()

  defp provider_message_format(_provider_config), do: :markdown

  defp provider_message_formatter(provider_config) when is_map(provider_config),
    do: Map.get(provider_config, :message_formatter)

  defp provider_message_formatter(_provider_config), do: nil

  defp normalize_format(nil), do: :markdown
  defp normalize_format(format) when format in ["", :none], do: nil

  defp normalize_format(format) when is_binary(format) do
    String.to_existing_atom(format)
  rescue
    ArgumentError -> nil
  end

  defp normalize_format(format), do: format

  defp format_text(text, _format, {module, function})
       when is_atom(module) and is_atom(function) do
    apply(module, function, [text])
  rescue
    _error -> text
  end

  defp format_text(text, nil, _formatter), do: text

  defp format_text(text, :plain_text, _formatter) do
    case markdown_to_html(text) do
      {:ok, html} -> HtmlUtils.html_to_text(html)
      {:error, _reason} -> text
    end
  end

  defp format_text(text, :html, _formatter) do
    case markdown_to_html(text) do
      {:ok, html} -> html
      {:error, _reason} -> text
    end
  end

  defp format_text(text, _unknown_format, _formatter), do: text

  defp ensure_metadata_map(metadata) when is_map(metadata), do: metadata
  defp ensure_metadata_map(_metadata), do: %{}

  defp put_format_metadata(metadata, format) when format in [:html, :plain_text, :markdown] do
    metadata
    |> Map.delete("format")
    |> Map.put(:format, format)
  end

  defp put_format_metadata(metadata, _format) do
    metadata
    |> Map.delete(:format)
    |> Map.delete("format")
  end

  defp markdown_to_html(text) when is_binary(text) do
    Zaq.Markdown.to_html(text)
  end
end
