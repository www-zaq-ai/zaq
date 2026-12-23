defmodule ZaqWeb.Live.BO.System.LicenseComponent do
  @moduledoc "Presents loaded Gateway licenses and delegates license operations to Engine."
  use ZaqWeb, :live_component

  alias Zaq.{Event, NodeRouter}
  alias ZaqWeb.Components.DesignSystem.{Button, CardShell, FeedbackBanner, Table}
  alias ZaqWeb.Components.MasterDetailLayout
  alias ZaqWeb.Helpers.DateFormat

  @file_limit 32_768

  embed_templates "license_upload.html"

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(
       started?: false,
       page: nil,
       cursor: nil,
       detail: nil,
       detail_unavailable?: false,
       busy: nil,
       read_error: nil,
       notice: nil,
       results: []
     )
     |> allow_upload(:license,
       accept: :any,
       max_entries: 1,
       max_file_size: @file_limit,
       validator: &validate_entry/1
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    if connected?(socket) and not socket.assigns.started? do
      {:ok, socket |> assign(:started?, true) |> load_history()}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_event(_event, _params, %{assigns: %{busy: busy}} = socket) when not is_nil(busy),
    do: {:noreply, socket}

  def handle_event("upload", _params, socket) do
    {:noreply, if(ready?(socket.assigns), do: upload(socket), else: socket)}
  end

  def handle_event("fetch", _params, socket) do
    if ready?(socket.assigns) and socket.assigns.page.fetch_supported do
      {:noreply, mutate(socket, :fetch)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("inspect", %{"id" => id}, socket) do
    %{page: page} = socket.assigns

    if ready?(socket.assigns) and Enum.any?(page.items, &(&1.license_id == id)) do
      {:noreply, inspect_license(socket, id, :manual)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("next", _params, %{assigns: %{page: %{next_cursor: cursor}}} = socket)
      when is_binary(cursor) do
    if ready?(socket.assigns),
      do:
        {:noreply,
         load_history(socket, %{snapshot: socket.assigns.page.snapshot, cursor: cursor})},
      else: {:noreply, socket}
  end

  def handle_event("first", _params, socket), do: {:noreply, load_history(socket)}

  def handle_event("remove_upload", %{"ref" => ref}, socket) do
    if Enum.any?(socket.assigns.uploads.license.entries, &(&1.ref == ref)),
      do: {:noreply, cancel_upload(socket, :license, ref)},
      else: {:noreply, socket}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async({:licensing, _, _}, {:ok, {:error, :unauthorized}}, socket) do
    {:noreply,
     assign(socket,
       busy: nil,
       page: nil,
       cursor: nil,
       detail: nil,
       detail_unavailable?: false,
       read_error: :unauthorized,
       notice: nil,
       results: []
     )}
  end

  def handle_async({:licensing, :list, {cursor, selection}}, {:ok, {:ok, page}}, socket) do
    socket = assign(socket, busy: nil, page: page, cursor: cursor, read_error: nil)

    case Enum.find(page.items, & &1.effective) do
      %{license_id: id} when selection == :show_current ->
        {:noreply, inspect_license(socket, id, :automatic)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_async({:licensing, :inspect, _}, {:ok, {:ok, detail}}, socket),
    do: {:noreply, assign(socket, busy: nil, detail: detail, read_error: nil)}

  def handle_async({:licensing, operation, _}, result, socket)
      when operation in [:upload, :fetch] do
    socket =
      case result do
        {:ok, {:ok, []}} ->
          assign(socket, notice: {:info, "Portal returned no applicable licenses."})

        {:ok, {:ok, results}} ->
          assign(socket, results: results)

        {:ok, {:error, reason}} ->
          assign(socket, notice: {:warning, operation_error(reason)})

        _ ->
          assign(socket, notice: {:warning, operation_error(:outcome_unknown)})
      end

    {:noreply, load_history(socket)}
  end

  def handle_async({:licensing, action, context}, result, socket) do
    reason =
      case result do
        {:ok, {:error, reason}} -> reason
        _ -> :unavailable
      end

    cond do
      stale_snapshot?(action, context, reason) ->
        socket =
          assign(socket,
            read_error: reason,
            notice: {:warning, "The selected snapshot expired. Loading current history."}
          )

        {:noreply, load_history(socket, %{}, :manual_selection)}

      action == :inspect and context == :automatic ->
        {:noreply, assign(socket, busy: nil, detail_unavailable?: true)}

      true ->
        page =
          if reason in [:not_bound, :denied, :unsupported],
            do: nil,
            else: socket.assigns.page

        {:noreply, assign(socket, busy: nil, read_error: reason, detail: nil, page: page)}
    end
  end

  defp stale_snapshot?(:inspect, _context, reason), do: reason in [:stale, :not_found]

  defp stale_snapshot?(:list, {cursor, _selection}, reason) when is_binary(cursor),
    do: reason in [:stale, :not_found]

  defp stale_snapshot?(_action, _context, _reason), do: false

  defp ready?(assigns), do: not is_nil(assigns.page) and is_nil(assigns.read_error)

  defp load_history(socket, params \\ %{}, selection \\ :show_current) do
    socket
    |> assign(detail: nil, detail_unavailable?: false)
    |> request(:list, params, {params[:cursor], selection})
  end

  defp inspect_license(socket, id, selection) do
    socket
    |> assign(detail_unavailable?: false)
    |> request(:inspect, %{license_id: id, snapshot: socket.assigns.page.snapshot}, selection)
  end

  defp mutate(socket, operation, params \\ %{}) do
    socket
    |> assign(notice: nil, results: [])
    |> request(operation, params)
  end

  defp request(socket, operation, params, context \\ nil) do
    event =
      params
      |> Map.put(:operation, operation)
      |> Event.new(:engine,
        actor: %{user_id: socket.assigns.operator_id},
        opts: [action: :extension_licensing, confidential: true]
      )

    socket
    |> assign(:busy, operation)
    |> start_async({:licensing, operation, context}, fn ->
      NodeRouter.dispatch(event).response
    end)
  end

  defp upload(socket) do
    with {[%{valid?: true}], []} <- uploaded_entries(socket, :license),
         [{:ok, bytes}] <- consume_uploaded_entries(socket, :license, &read_upload/2) do
      mutate(socket, :upload, %{artifact: bytes})
    else
      _ ->
        assign(socket,
          results: [],
          notice: {:error, "Choose one complete .zaqlic file up to 32 KiB."}
        )
    end
  end

  defp validate_entry(%{client_name: name, client_size: size}) do
    cond do
      String.downcase(Path.extname(name), :ascii) != ".zaqlic" -> {:error, :wrong_extension}
      size <= 0 -> {:error, :empty_file}
      true -> :ok
    end
  end

  defp read_upload(%{path: path}, entry) do
    result =
      with :ok <- validate_entry(entry),
           {:ok, bytes} <- File.open(path, [:read, :binary], &IO.binread(&1, @file_limit + 1)),
           true <- is_binary(bytes) and byte_size(bytes) in 1..@file_limit do
        {:ok, bytes}
      else
        _ -> :invalid_file
      end

    {:ok, result}
  end

  defp upload_error(:too_large), do: "This file exceeds 32 KiB."
  defp upload_error(:too_many_files), do: "Choose only one file."
  defp upload_error(:empty_file), do: "This file is empty."
  defp upload_error(_), do: "Choose a .zaqlic file."

  defp operation_error(:outcome_unknown),
    do: "The result is unknown. Check the reloaded history before trying again."

  defp operation_error(:invalid_argument), do: "The Gateway rejected the request or license file."
  defp operation_error(:conflict), do: "The Gateway reported a license conflict."
  defp operation_error(:denied), do: "The Gateway denied this license operation."
  defp operation_error(:rate_limited), do: "The Gateway is rate limited. Try again later."
  defp operation_error(:time_integrity), do: "The Gateway could not confirm its clock."
  defp operation_error(:unsupported), do: "The Gateway does not support this operation."
  defp operation_error(:not_bound), do: "Complete Gateway enrollment before loading licenses."
  defp operation_error(:busy), do: "The Gateway is handling another request. Try again shortly."
  defp operation_error(_), do: "The Gateway could not complete this operation."

  defp history_error(:unsupported),
    do: "This Gateway version does not support license management."

  defp history_error(:not_bound), do: operation_error(:not_bound)
  defp history_error(:denied), do: "The Gateway denied access to license history."
  defp history_error(:unauthorized), do: "Only super admins can manage Gateway licenses."
  defp history_error(:busy), do: operation_error(:busy)
  defp history_error(_), do: "License history is unavailable."

  defp state_badge(:ACTIVE), do: {"Current", :success}
  defp state_badge(:SCHEDULED), do: {"Upcoming", :accent}
  defp state_badge(:REPLACEMENT_PENDING), do: {"Replacement pending", :warning}
  defp state_badge(:AWAITING_ONLINE), do: {"Awaiting online authorization", :warning}
  defp state_badge(:BLOCKED), do: {"Blocked", :danger}
  defp state_badge(:CONFLICT), do: {"Conflict", :danger}
  defp state_badge(:EXPIRED), do: {"Expired", :neutral}
  defp state_badge(:SUPERSEDED), do: {"Superseded", :neutral}

  defp compatibility_badge(:SUPPORTED), do: {"Supported", :success}
  defp compatibility_badge(:UNKNOWN), do: {"Unknown", :warning}
  defp compatibility_badge(:UNSUPPORTED_VERSION), do: {"Unsupported version", :warning}
  defp compatibility_badge(:INVALID_PARAMETERS), do: {"Invalid parameters", :warning}
  defp compatibility_badge(_), do: {"Not reported", :neutral}

  defp entitlement_groups(entitlements) do
    entitlements
    |> Enum.sort()
    |> Enum.group_by(fn {_name, entry} ->
      case entry.compatibility do
        :SUPPORTED ->
          :supported

        status when status in [:UNKNOWN, :UNSUPPORTED_VERSION, :INVALID_PARAMETERS] ->
          :unavailable

        _ ->
          :not_reported
      end
    end)
  end

  defp compatibility_warning([]), do: nil
  defp compatibility_warning([_]), do: "1 entitlement is unavailable on this Gateway."

  defp compatibility_warning(entries),
    do: "#{length(entries)} entitlements are unavailable on this Gateway."

  defp outcome_badge(:ACTIVATED), do: {"Activated by Gateway", :success}
  defp outcome_badge(:STAGED), do: {"Loaded, not active", :accent}
  defp outcome_badge(:UNCHANGED), do: {"Already loaded", :neutral}
  defp outcome_badge(:INVALID), do: {"Rejected", :danger}
  defp outcome_badge(:CONFLICT), do: {"Conflict", :danger}
  defp outcome_badge(:BLOCKED), do: {"Blocked", :warning}
  defp outcome_badge(:UNAVAILABLE), do: {"Unavailable", :warning}
  defp outcome_badge(:OUTCOME_UNKNOWN), do: {"Outcome unknown", :warning}

  defp license_datetime(seconds),
    do: seconds |> DateTime.from_unix!() |> DateFormat.format_datetime_seconds()
end
