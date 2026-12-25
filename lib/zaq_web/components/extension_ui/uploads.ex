defmodule ZaqWeb.Components.ExtensionUI.Uploads do
  @moduledoc """
  Holds temporary LiveView uploads for validated file bindings. A submit
  consumes at most one complete file and returns only its bounded bytes.
  """

  import Phoenix.LiveView,
    only: [
      allow_upload: 3,
      cancel_upload: 3,
      consume_uploaded_entries: 3,
      disallow_upload: 2,
      uploaded_entries: 2
    ]

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.UiPayload
  alias ZaqWeb.Components.ExtensionUI.{Renderer, Submission}

  @doc "Configures native pickers using local node IDs and validated limits."
  def install(socket, prefix, token, view) do
    for {id, %{profile: %{binding: profile}, node: %{binding: binding}}} <- view.graph.nodes,
        profile in [:file, :file_picker],
        reduce: {socket, %{}} do
      {socket, pickers} ->
        name = Renderer.upload_name(prefix, id, token)

        socket =
          allow_upload(socket, name,
            accept: :any,
            max_entries: 1,
            max_file_size: binding.max_bytes,
            validator: &validate_entry(&1, binding)
          )

        {socket, Map.put(pickers, id, {name, binding})}
    end
  end

  @doc "Cancels temporary files and returns the retired picker names for cleanup."
  def retire(socket, pickers) do
    names = Enum.map(pickers, fn {_id, {name, _binding}} -> name end)
    socket = Enum.reduce(names, socket, &cancel_entries(&2, &1))
    {socket, names}
  end

  @doc "Removes retired configs after LiveView unregisters their cancelled uploads."
  def prune(socket, names) do
    Enum.reduce(names, {socket, []}, fn name, {socket, waiting} ->
      case uploaded_entries(socket, name) do
        {[], []} ->
          socket = disallow_upload(socket, name)
          {Phoenix.Component.update(socket, :uploads, &Map.delete(&1, name)), waiting}

        _closing ->
          {cancel_entries(socket, name), [name | waiting]}
      end
    end)
  end

  defp cancel_entries(socket, name) do
    {complete, pending} = uploaded_entries(socket, name)

    Enum.reduce(complete ++ pending, socket, fn entry, socket ->
      if entry.cancelled?, do: socket, else: cancel(socket, name, entry.ref)
    end)
  end

  @doc "Cancels an entry while LiveView still owns its upload registration."
  def cancel(socket, name, ref) do
    cancel_upload(socket, name, ref)
  catch
    # LiveView unregisters the entry when it handles the upload channel's DOWN.
    :exit, {reason, {GenServer, :call, _args}} when reason in [:noproc, :normal, :shutdown] ->
      socket

    :exit, {{:shutdown, _reason}, {GenServer, :call, _args}} ->
      socket
  end

  @doc "Consumes the complete file belonging to the submitting control's form."
  def consume(socket, %{view: view, uploads: pickers}, form_id) do
    with [%{node: %{node_id: id}}] <- Map.values(Submission.inputs(view, form_id)),
         {name, binding} <- Map.get(pickers, id),
         {[%{valid?: true, cancelled?: false}], []} <- uploaded_entries(socket, name),
         [{:ok, bytes}] <- consume_uploaded_entries(socket, name, &read(&1, &2, binding)) do
      {:ok, %UiPayload{kind: :PAYLOAD_KIND_BINARY_FILE, binding_id: binding.id, data: bytes}}
    else
      _ -> :error
    end
  catch
    :exit, {reason, {GenServer, :call, _args}} when reason in [:noproc, :normal, :shutdown] ->
      :error

    :exit, {{:shutdown, _reason}, {GenServer, :call, _args}} ->
      :error
  end

  defp validate_entry(entry, binding) do
    cond do
      String.downcase(Path.extname(entry.client_name), :ascii) != binding.extension ->
        {:error, :wrong_extension}

      entry.client_size not in 1..binding.max_bytes ->
        {:error, :invalid_size}

      true ->
        :ok
    end
  end

  defp read(%{path: path}, entry, binding) do
    result =
      with :ok <- validate_entry(entry, binding),
           {:ok, bytes} <-
             File.open(path, [:read, :binary], &IO.binread(&1, binding.max_bytes + 1)),
           true <- is_binary(bytes) and byte_size(bytes) in 1..binding.max_bytes do
        {:ok, bytes}
      else
        _ -> :error
      end

    {:ok, result}
  end
end
