defmodule Zaq.TestSupport.DriveMoveCatalog do
  @moduledoc "In-memory Drive connector for testing actual parent changes through Channels."

  use Agent

  alias Jido.Connect.Google.Drive
  alias Jido.Connect.Google.Drive.Actions.ListFiles
  alias Zaq.Engine.{ChannelConfig, Connect}
  alias Zaq.Repo

  def create_credential! do
    {:ok, credential} =
      Connect.create_credential(%{
        name: "cred-#{System.unique_integer([:positive])}",
        provider: "google_drive",
        auth_kind: "oauth2",
        request_format: "bearer",
        user_level: false,
        metadata: %{},
        client_id: "client",
        client_secret: "secret",
        scopes: ["https://www.googleapis.com/auth/drive.metadata.readonly"]
      })

    credential
  end

  def create_active_grant!(credential, resource_id, owner_type \\ "org") do
    config = Repo.get!(ChannelConfig, resource_id)

    config
    |> ChannelConfig.changeset(%{
      "settings" => %{"connect" => %{"credential_id" => Integer.to_string(credential.id)}}
    })
    |> Repo.update!()

    {:ok, grant} =
      Connect.issue_grant(%{
        credential_id: credential.id,
        auth_kind: "oauth2",
        resource_type: "data_source",
        resource_id: resource_id,
        owner_type: owner_type,
        owner_id: nil,
        request_format: "bearer",
        metadata: %{},
        status: "active",
        access_token: "access-token",
        refresh_token: "refresh-token",
        scopes: ["https://www.googleapis.com/auth/drive.metadata.readonly"]
      })

    grant
  end

  def start_link({owner, nodes, opts}) do
    items =
      Map.new(nodes, fn {id, name, mime, parents} ->
        {id, %{"id" => id, "name" => name, "mimeType" => mime, "parents" => parents}}
      end)

    Agent.start_link(fn -> %{owner: owner, items: items, opts: opts} end, name: __MODULE__)
  end

  def tools(opts) do
    provider = Keyword.fetch!(opts, :provider)

    for {id, verb} <- [
          {"google.drive.file.get", :get},
          {"google.drive.file.update", :update},
          {"google.drive.files.list", :list}
        ] do
      %{
        type: :action,
        id: id,
        resource: :file,
        verb: verb,
        auth_profiles: [:user],
        provider: provider
      }
    end
  end

  def describe_tool({_provider, "google.drive.file.update" = id}, _opts),
    do: Jido.Connect.action(Drive, id)

  def describe_tool({_provider, _action}, _opts), do: {:ok, %{input: [%{name: :fields}]}}

  def call_tool({_provider, "google.drive.file.get"}, params, _opts) do
    id = params["file_id"] || params[:file_id]

    case item(id) do
      nil -> {:error, :not_found}
      file -> {:ok, %{file: file}}
    end
  end

  def call_tool({_provider, "google.drive.files.list"}, params, _opts) do
    %{owner: owner} = state = Agent.get(__MODULE__, & &1)
    {:ok, parsed} = Zoi.parse(ListFiles.schema(), params)
    send(owner, {:drive_move_list, params})

    cond do
      state.opts[:list_result] -> state.opts[:list_result]
      state.opts[:repeat_cursor?] -> {:ok, %{files: [], next_page_token: "more"}}
      state.opts[:paginated?] -> paginated_files(state.items, params)
      true -> directory_files(state.items, parsed.query, state.opts[:shared_with_me] || [])
    end
  end

  def call_tool({_provider, "google.drive.file.update"} = ref, params, opts) do
    {:ok, action} = describe_tool(ref, opts)

    with {:ok, input} <- Zoi.parse(action.input_schema, params) do
      action.handler.run(input, %{credentials: %{google_drive_client: __MODULE__}})
    end
  end

  def get_file(%{file_id: id}, _token) do
    case item(id) do
      nil -> {:error, :not_found}
      file -> client_file(file)
    end
  end

  def update_file(input, _token) do
    params = Zaq.Utils.Map.stringify_keys(input)
    Agent.get_and_update(__MODULE__, &apply_update(&1, params))
  end

  defp apply_update(state, params) do
    send(state.owner, {:drive_move_update, params})
    id = params["file_id"]
    source = Map.fetch!(state.items, id)

    case state.opts[:update_result] do
      :unconfirmed ->
        {client_file(source), state}

      {:error, _} = error ->
        {error, state}

      nil ->
        moved = update_metadata(source, params)
        {client_file(moved), put_in(state.items[id], moved)}
    end
  end

  defp client_file(file) do
    {:ok,
     %{
       file_id: file["id"],
       name: file["name"],
       mime_type: file["mimeType"],
       parents: file["parents"],
       permissions: file["permissions"] || []
     }}
  end

  defp update_metadata(source, params) do
    remaining = source["parents"] -- String.split(params["remove_parents"] || "", ",")
    parents = if params["add_parents"], do: [params["add_parents"] | remaining], else: remaining
    %{source | "parents" => parents, "name" => params["name"] || source["name"]}
  end

  def item(id), do: Agent.get(__MODULE__, &Map.get(&1.items, id))

  def put_opt(key, value),
    do:
      Agent.update(__MODULE__, &update_in(&1.opts, fn opts -> Keyword.put(opts, key, value) end))

  def put_permissions(id, permissions) do
    Agent.update(__MODULE__, &put_in(&1.items[id]["permissions"], permissions))
  end

  defp paginated_files(items, %{"page_token" => "more"}),
    do: {:ok, %{files: [items["report-two"], items["archive"]]}}

  defp paginated_files(items, _params),
    do: {:ok, %{files: [items["report-one"]], next_page_token: "more"}}

  defp directory_files(items, query, shared_with_me) do
    [_, parent] = Regex.run(~r/'([^']+)' in parents/, query)
    shared_ids = if query =~ "sharedWithMe = true", do: shared_with_me, else: []

    records =
      items
      |> Map.values()
      |> Enum.filter(&(parent in &1["parents"] or &1["id"] in shared_ids))

    {:ok, %{files: Enum.sort_by(records, & &1["id"])}}
  end
end
