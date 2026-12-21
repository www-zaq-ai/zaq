defmodule Zaq.Channels.ProviderCatalog do
  @moduledoc """
  Centralized provider metadata for Channels and Data Sources.
  """

  @file_capabilities [
    :list_items,
    :count_items,
    :list_principals,
    :count_principals,
    :get_item_metadata,
    :list_item_versions,
    :download_items,
    :export_items,
    :get_export_options,
    :watch_item,
    :watch_collection,
    :list_collection_changes,
    :unwatch_item,
    :create_item,
    :update_item,
    :move_item,
    :delete_item,
    :search_items
  ]

  @sheet_capabilities [
    :sheet_inspect,
    :sheet_get,
    :sheet_create,
    :sheet_add_tab,
    :sheet_update_values,
    :sheet_format_range,
    :sheet_append_values,
    :sheet_clear_values,
    :sheet_delete_tab
  ]

  @labels %{
    "web_widget" => "Web Widget",
    "slack" => "Slack",
    "teams" => "Microsoft Teams",
    "microsoft_teams" => "Microsoft Teams",
    "mattermost" => "Mattermost",
    "discord" => "Discord",
    "telegram" => "Telegram",
    "webhook" => "Webhook",
    "email" => "Email",
    "email:imap" => "Email IMAP",
    "email:smtp" => "Email SMTP",
    "disk" => "Disk",
    "google_drive" => "Google Drive",
    "sharepoint" => "SharePoint"
  }

  @root_folder_defaults %{
    "google_drive" => "root",
    "sharepoint" => "/",
    "disk" => "/"
  }

  @export_format_labels %{
    "application/epub+zip" => "EPUB (.epub)",
    "application/msword" => "Word Document (.doc)",
    "application/pdf" => "PDF (.pdf)",
    "application/rtf" => "Rich Text (.rtf)",
    "application/vnd.google-apps.script+json" => "Apps Script (.json)",
    "application/vnd.ms-excel" => "Excel Workbook (.xls)",
    "application/vnd.ms-powerpoint" => "PowerPoint Presentation (.ppt)",
    "application/vnd.oasis.opendocument.presentation" => "OpenDocument Presentation (.odp)",
    "application/vnd.oasis.opendocument.spreadsheet" => "OpenDocument Spreadsheet (.ods)",
    "application/vnd.oasis.opendocument.text" => "OpenDocument Text (.odt)",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation" =>
      "PowerPoint Presentation (.pptx)",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" =>
      "Excel Workbook (.xlsx)",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document" =>
      "Word Document (.docx)",
    "application/x-zip-compressed" => "ZIP archive (.zip)",
    "application/zip" => "ZIP archive (.zip)",
    "image/bmp" => "Bitmap (.bmp)",
    "image/gif" => "GIF image (.gif)",
    "image/jpeg" => "JPEG image (.jpg)",
    "image/png" => "PNG image (.png)",
    "image/svg+xml" => "SVG image (.svg)",
    "image/tiff" => "TIFF image (.tiff)",
    "image/webp" => "WebP image (.webp)",
    "text/csv" => "CSV (.csv)",
    "text/html" => "HTML (.html)",
    "text/markdown" => "Markdown (.md)",
    "text/plain" => "Plain text (.txt)",
    "text/rtf" => "Rich Text (.rtf)",
    "text/tab-separated-values" => "Tab-separated values (.tsv)",
    "video/mp4" => "MP4 video (.mp4)"
  }

  @drive_export_defaults %{
    "application/vnd.google-apps.document" => "application/pdf",
    "application/vnd.google-apps.drawing" => "image/png",
    "application/vnd.google-apps.form" => "application/zip",
    "application/vnd.google-apps.mail-layout" => "text/plain",
    "application/vnd.google-apps.pic" => "image/png",
    "application/vnd.google-apps.presentation" => "application/pdf",
    "application/vnd.google-apps.script" => "application/vnd.google-apps.script+json",
    "application/vnd.google-apps.site" => "text/plain",
    "application/vnd.google-apps.spreadsheet" =>
      "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "application/vnd.google-apps.vid" => "video/mp4"
  }

  @spec export_format_labels() :: %{String.t() => String.t()}
  def export_format_labels, do: @export_format_labels

  @doc "Returns configuration defaults only for formats reported by the provider."
  @spec suggested_export_defaults(String.t(), map()) :: %{String.t() => String.t()}
  def suggested_export_defaults("google_drive", available_formats) do
    for {native_mime, export_mime} <- @drive_export_defaults,
        export_mime in Map.get(available_formats, native_mime, []),
        into: %{},
        do: {native_mime, export_mime}
  end

  def suggested_export_defaults(_provider, _available_formats), do: %{}

  @spec label(String.t()) :: String.t()
  def label(provider) when is_binary(provider) do
    Map.get(@labels, provider, provider |> String.replace("_", " ") |> String.capitalize())
  end

  @spec root_folder_default(String.t()) :: String.t()
  def root_folder_default(provider) when is_binary(provider) do
    Map.get(@root_folder_defaults, provider, "root")
  end

  @spec credential_provider(String.t()) :: String.t()
  def credential_provider(provider) when is_binary(provider), do: provider

  @spec credential_request_format(String.t()) :: String.t()
  def credential_request_format(_provider), do: "bearer"

  @spec oauth_module(String.t()) :: {:ok, module()} | {:error, term()}
  def oauth_module("google_drive"), do: {:ok, Jido.Connect.Google.OAuth}

  def oauth_module(provider) when is_binary(provider), do: {:error, :unsupported}

  @spec connector_provider_for_capability(String.t(), atom()) :: atom()
  def connector_provider_for_capability("google_drive", capability)
      when capability in @sheet_capabilities,
      do: :google_sheets

  def connector_provider_for_capability("google_drive", capability)
      when capability in @file_capabilities,
      do: :google_drive

  def connector_provider_for_capability(provider, _capability) when is_binary(provider),
    do: provider |> String.trim() |> to_existing_provider_atom()

  defp to_existing_provider_atom(provider) when is_binary(provider) do
    String.to_existing_atom(provider)
  rescue
    ArgumentError -> :unkown_provider
  end

  @spec capability_action_suffixes(atom()) :: [String.t()]
  def capability_action_suffixes(:list_items), do: ["files.list", "file.list"]
  def capability_action_suffixes(:list_principals), do: ["permissions.list", "permission.list"]
  def capability_action_suffixes(:get_item_metadata), do: ["file.get"]
  def capability_action_suffixes(:list_item_versions), do: ["revisions.list", "revision.list"]
  def capability_action_suffixes(:download_items), do: ["file.download"]
  def capability_action_suffixes(:export_items), do: ["file.export"]
  def capability_action_suffixes(:get_export_options), do: ["about.get"]
  def capability_action_suffixes(:watch_item), do: ["file.watch"]
  def capability_action_suffixes(:watch_collection), do: ["collection.watch"]
  def capability_action_suffixes(:list_collection_changes), do: ["collection.changes.list"]
  def capability_action_suffixes(:unwatch_item), do: ["channel.stop"]
  def capability_action_suffixes(:create_item), do: ["file.create"]
  def capability_action_suffixes(:update_item), do: ["file.update"]
  def capability_action_suffixes(:delete_item), do: ["file.delete"]
  def capability_action_suffixes(:search_items), do: ["files.search", "file.search", "files.list"]

  def capability_action_suffixes(:sheet_inspect), do: ["spreadsheet.get"]
  def capability_action_suffixes(:sheet_get), do: ["values.get"]
  def capability_action_suffixes(:sheet_create), do: ["spreadsheet.create"]
  def capability_action_suffixes(:sheet_add_tab), do: ["sheet.add"]

  def capability_action_suffixes(:sheet_update_values),
    do: ["values.update", "values.batch_update"]

  def capability_action_suffixes(:sheet_append_values), do: ["values.append"]
  def capability_action_suffixes(:sheet_format_range), do: ["google.sheets.range.format"]
  def capability_action_suffixes(:sheet_clear_values), do: ["values.clear", "values.batch_clear"]
  def capability_action_suffixes(:sheet_delete_tab), do: ["sheet.delete"]
  def capability_action_suffixes(_capability), do: []
end
