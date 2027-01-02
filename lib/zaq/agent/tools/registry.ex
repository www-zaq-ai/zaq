defmodule Zaq.Agent.Tools.Registry do
  @moduledoc """
  Whitelisted tool registry for BO-managed custom agents.

  This module is intentionally code-configured so runtime declarations cannot
  execute arbitrary modules.
  """

  alias Ecto.Changeset
  alias Jido.Action.Catalog.Entry
  alias Jido.AI.ToolRegistry
  alias Zaq.Accounts.BOActor
  alias Zaq.ActionCatalog
  alias Zaq.Agent.ProviderModels

  @type descriptor :: %{
          required(:key) => String.t(),
          required(:label) => String.t(),
          required(:description) => String.t(),
          required(:module) => module()
        }

  @type model_tool_capability :: :supported | :unsupported | :unknown

  @tools [
    %{
      key: "accounts.fetch_history",
      label: "Recall conversation history",
      description:
        "Search and recall the requesting person's past conversations by topic and/or time period (self-access only; admin runs may target a person via explicit skip_permissions)",
      module: Zaq.Agent.Tools.Accounts.History
    },
    %{
      key: "accounts.notify_users",
      label: "Notify BO users",
      description:
        "Send one notification to BO users selected with resources.query; only user ids are trusted and Engine resolves canonical delivery addresses",
      module: Zaq.Agent.Tools.Accounts.NotifyUsers
    },
    %{
      key: "answering.search_knowledge_base",
      label: "Search knowledge base",
      description: "Search the ZAQ knowledge base with a refined query (answering-only)",
      module: Zaq.Agent.Tools.SearchKnowledgeBase
    },
    %{
      key: "answering.knowledge_base_overview",
      label: "Knowledge Base Overview",
      description:
        "Shows the user what documents exist in the knowledge base, how many are indexed, and their ingestion status — without reading document content (answering-only)",
      module: Zaq.Agent.Tools.KnowledgeBaseOverview
    },
    %{
      key: "answering.get_knowledge_base_chunks",
      label: "Get knowledge base chunks",
      description:
        "Fetch exact chunk IDs, including previous/next IDs, to expand context explicitly",
      module: Zaq.Agent.Tools.GetKnowledgeBaseChunks
    },
    %{
      key: "general.encode_base64",
      label: "Encode Base64",
      description:
        "Encode text as Base64, in the standard or URL-safe alphabet, with optional padding",
      module: Zaq.Agent.Tools.General.EncodeBase64
    },
    %{
      key: "general.evaluate_decisions",
      label: "Evaluate decisions",
      description:
        "Evaluate supplied state with the global decision model, returning typed values and optional alternative probabilities",
      module: Zaq.Agent.Actions.EvaluateDecisions
    },
    %{
      key: "general.transcribe_audio",
      label: "Transcribe audio",
      description:
        "Transcribe an authorized audio Record using the global transcription model, returning text",
      module: Zaq.Agent.Actions.TranscribeAudio
    },
    %{
      key: "general.transcribe_image",
      label: "Transcribe image",
      description:
        "Describe an authorized image Record or extract its text using a prompt and the configured image-to-text model",
      module: Zaq.Agent.Actions.TranscribeImage
    },
    %{
      key: "general.decode_base64",
      label: "Decode Base64",
      description:
        "Decode a Base64 string back to text, auto-detecting the standard or URL-safe " <>
          "alphabet and tolerating missing padding and line breaks",
      module: Zaq.Agent.Tools.General.DecodeBase64
    },
    %{
      key: "general.encode_json",
      label: "Encode JSON",
      description:
        "Serialise a value to a JSON string, compact for the wire or indented for a reader",
      module: Zaq.Agent.Tools.General.EncodeJson
    },
    %{
      key: "general.decode_json",
      label: "Decode JSON",
      description:
        "Parse a JSON string into a value, accepting any top-level type and tolerating " <>
          "surrounding whitespace and a wrapping Markdown code fence",
      module: Zaq.Agent.Tools.General.DecodeJson
    },
    %{
      key: "general.http_request",
      label: "HTTP request",
      description:
        "Send an HTTP request to an external API — turn what the documentation specifies " <>
          "(method, url, headers, body) into a validated request, send it, and return the " <>
          "status, headers, and body. Credentials are passed as named references, resolved " <>
          "on the channels node: the agent never holds a secret or opens a socket.",
      module: Zaq.Agent.Tools.General.HttpRequest
    },
    %{
      key: "conversation.persist_message_history",
      label: "Persist message history",
      description:
        "Persist one user or assistant message into the correct conversation history, creating the conversation when needed",
      module: Zaq.Agent.Tools.Conversations.PersistMessageHistory
    },
    %{
      key: "message.upsert_incoming_routing_rules",
      label: "Update incoming routing rules",
      description:
        "Create, update, or clear one or more incoming-message routing rules used by Engine message routing",
      module: Zaq.Agent.Tools.Messages.UpsertIncomingRoutingRules
    },
    %{
      key: "people.ensure_person",
      label: "Ensure person",
      description: "Find or create a Person from a communication channel identifier",
      module: Zaq.Agent.Tools.People.EnsurePerson
    },
    %{
      key: "people.notify_person",
      label: "Notify person",
      description:
        "Send a person a notification via email or chat; reuse the same person and exact subject to continue an existing email thread",
      module: Zaq.Agent.Tools.People.NotifyPerson
    },
    %{
      key: "people.update_person",
      label: "Update person",
      description:
        "Update person fields and channels, with optional merge using explicit survivor precedence",
      module: Zaq.Agent.Tools.People.UpdatePerson
    },
    %{
      key: "resources.query",
      label: "Query resources",
      description:
        "Query allowlisted ZAQ resources: agent, mcp, skill, user, person, ai_provider, channel_config, incoming_message_routing_rule. Supports describe, get, search, filters, sorting, and pagination.",
      module: Zaq.Agent.Tools.Resources.QueryResources
    },
    %{
      key: "data_source.get_document",
      label: "Get document",
      description: "Get a document by id from a specific datasource provider",
      module: Zaq.Agent.Tools.DataSource.GetDocument
    },
    %{
      key: "data_source.list_documents",
      label: "List documents",
      description: "Browse file and folder metadata by canonical folder ID, one page at a time",
      module: Zaq.Agent.Tools.DataSource.ListDocuments
    },
    %{
      key: "data_source.search_documents",
      label: "Search documents",
      description: "Search document metadata for a specific datasource provider",
      module: Zaq.Agent.Tools.DataSource.SearchDocuments
    },
    %{
      key: "data_source.download_document",
      label: "Download document",
      description: "Download a document and return a normalized record with content",
      module: Zaq.Agent.Tools.DataSource.DownloadDocument
    },
    %{
      key: "data_source.create_document",
      label: "Create document",
      description: "Create a document on a specific datasource provider",
      module: Zaq.Agent.Tools.DataSource.CreateDocument
    },
    %{
      key: "data_source.update_document",
      label: "Update document",
      description: "Update a document by id on a specific datasource provider",
      module: Zaq.Agent.Tools.DataSource.UpdateDocument
    },
    %{
      key: "data_source.update_document_permissions",
      label: "Update document permissions",
      description:
        "Add, update, or revoke direct permissions on a loaded datasource file or folder",
      module: Zaq.Agent.Tools.DataSource.UpdateDocumentPermissions
    },
    %{
      key: "data_source.delete_document",
      label: "Delete document",
      description: "Delete a loaded datasource record",
      module: Zaq.Agent.Tools.DataSource.DeleteDocument
    },
    %{
      key: "data_source.get_sheet",
      label: "Get sheet",
      description: "Read spreadsheet data from a specific datasource provider",
      module: Zaq.Agent.Tools.Sheets.GetSheet
    },
    %{
      key: "data_source.inspect_sheet",
      label: "Inspect sheet",
      description: "Inspect spreadsheet metadata from a specific datasource provider",
      module: Zaq.Agent.Tools.Sheets.InspectSheet
    },
    %{
      key: "data_source.create_sheet",
      label: "Create sheet",
      description: "Create a spreadsheet on a specific datasource provider",
      module: Zaq.Agent.Tools.Sheets.CreateSheet
    },
    %{
      key: "data_source.add_sheet_tab",
      label: "Add sheet tab",
      description: "Add a tab to a spreadsheet on a specific datasource provider",
      module: Zaq.Agent.Tools.Sheets.AddSheetTab
    },
    %{
      key: "data_source.update_sheet_values",
      label: "Update sheet values",
      description: "Update values in a spreadsheet range on a specific datasource provider",
      module: Zaq.Agent.Tools.Sheets.UpdateSheetValues
    },
    %{
      key: "data_source.append_sheet_values",
      label: "Append sheet values",
      description: "Append rows to a spreadsheet range on a specific datasource provider",
      module: Zaq.Agent.Tools.Sheets.AppendSheetValues
    },
    %{
      key: "data_source.clear_sheet_values",
      label: "Clear sheet values",
      description: "Clear values in a spreadsheet range on a specific datasource provider",
      module: Zaq.Agent.Tools.Sheets.ClearSheetValues
    },
    %{
      key: "data_source.delete_sheet_tab",
      label: "Delete sheet tab",
      description: "Delete a tab in a spreadsheet on a specific datasource provider",
      module: Zaq.Agent.Tools.Sheets.DeleteSheetTab
    },
    ## Requires permission
    # %{
    #   key: "files.read_file",
    #   label: "Read file",
    #   description: "Read file contents from a path",
    #   module: Jido.Tools.Files.ReadFile
    # },
    ## Requires permission
    # %{
    #   key: "files.write_file",
    #   label: "Write file",
    #   description: "Write content to a file path",
    #   module: Jido.Tools.Files.WriteFile
    # },
    ## Requires permission
    # %{
    #   key: "files.copy_file",
    #   label: "Copy file",
    #   description: "Copy a file to another path",
    #   module: Jido.Tools.Files.CopyFile
    # },
    ## Requires permission
    # %{
    #   key: "files.move_file",
    #   label: "Move file",
    #   description: "Move or rename a file path",
    #   module: Jido.Tools.Files.MoveFile
    # },
    ## Requires permission
    # %{
    #   key: "files.delete_file",
    #   label: "Delete file",
    #   description: "Delete a file or directory path",
    #   module: Jido.Tools.Files.DeleteFile
    # },
    # ## we need to see if we can call an action `ListDirectory` before doing it,
    # %{
    #   key: "files.make_directory",
    #   label: "Make directory",
    #   description: "Create a directory path",
    #   module: Jido.Tools.Files.MakeDirectory
    # },
    ## Requires permission
    # %{
    #   key: "files.list_directory",
    #   label: "List directory",
    #   description: "List entries in a directory path",
    #   module: Jido.Tools.Files.ListDirectory
    # },
    %{
      key: "ingestion.convert_document_to_markdown",
      label: "Convert document to Markdown",
      description: "Convert a materialized download to Markdown without indexing",
      module: Zaq.Agent.Tools.Ingestion.ConvertDocumentToMarkdown
    },
    %{
      key: "ingestion.chunk_content",
      label: "Chunk content",
      description: "Split Markdown or plain text into ordered searchable chunks",
      module: Zaq.Agent.Tools.Ingestion.ChunkContent
    },
    %{
      key: "ingestion.generate_embeddings",
      label: "Generate embeddings",
      description: "Generate vectors for a bounded, ordered list of texts without indexing",
      module: Zaq.Agent.Tools.Ingestion.GenerateEmbeddings
    },
    %{
      key: "ingestion.store_embedded_chunks",
      label: "Store embedded chunks",
      description: "Index supplied chunks and vectors for a verified source as a super admin",
      module: Zaq.Agent.Tools.Ingestion.StoreEmbeddedChunks
    },
    %{
      key: "ingestion.index_document",
      label: "Index document",
      description: "Queue a signed download as a super admin and return its root job ID",
      module: Zaq.Agent.Tools.Ingestion.IndexDocument
    },
    %{
      key: "ingestion.set_document_watch",
      label: "Set document watch",
      description: "Start or stop watching signed file or folder Records for changes",
      module: Zaq.Agent.Tools.Ingestion.SetDocumentWatch
    },
    %{
      key: "basic.get_job_status",
      label: "Get background job status",
      description: "Monitor an authorized background job tree by root job ID",
      module: Zaq.Agent.Tools.General.GetJobStatus
    },
    %{
      key: "basic.sleep",
      label: "Sleep",
      description: "Pause execution for a duration",
      module: Jido.Tools.Basic.Sleep
    },
    %{
      key: "basic.log",
      label: "Log",
      description: "Write a log message",
      module: Jido.Tools.Basic.Log
    },
    %{
      key: "basic.todo",
      label: "Todo",
      description: "Record a TODO note",
      module: Jido.Tools.Basic.Todo
    },
    %{
      key: "basic.random_sleep",
      label: "Random sleep",
      description: "Pause for a random duration",
      module: Jido.Tools.Basic.RandomSleep
    },
    %{
      key: "basic.increment",
      label: "Increment",
      description: "Increment a numeric value",
      module: Jido.Tools.Basic.Increment
    },
    %{
      key: "basic.decrement",
      label: "Decrement",
      description: "Decrement a numeric value",
      module: Jido.Tools.Basic.Decrement
    },
    %{
      key: "basic.noop",
      label: "Noop",
      description: "No operation",
      module: Jido.Tools.Basic.Noop
    },
    %{
      key: "basic.inspect",
      label: "Inspect",
      description: "Inspect and print a value",
      module: Jido.Tools.Basic.Inspect
    },
    %{
      key: "basic.today",
      label: "Today",
      description: "Get current date",
      module: Jido.Tools.Basic.Today
    },
    %{
      key: "arithmetic.add",
      label: "Add",
      description: "Add two numbers",
      module: Jido.Tools.Arithmetic.Add
    },
    %{
      key: "arithmetic.subtract",
      label: "Subtract",
      description: "Subtract two numbers",
      module: Jido.Tools.Arithmetic.Subtract
    },
    %{
      key: "arithmetic.multiply",
      label: "Multiply",
      description: "Multiply two numbers",
      module: Jido.Tools.Arithmetic.Multiply
    },
    %{
      key: "arithmetic.divide",
      label: "Divide",
      description: "Divide two numbers",
      module: Jido.Tools.Arithmetic.Divide
    },
    %{
      key: "arithmetic.square",
      label: "Square",
      description: "Square a number",
      module: Jido.Tools.Arithmetic.Square
    },
    %{
      key: "workflow.condition",
      label: "Condition",
      description: "Matches field comparisons against an input map using all/any groups",
      module: Zaq.Agent.Tools.Workflow.Condition
    },
    %{
      key: "workflow.run_agent",
      label: "Run agent",
      description:
        "Run another configured agent by id with template-variable substitution and return its answer",
      module: Zaq.Agent.Tools.Workflow.RunAgent
    },
    %{
      key: "workflow.to_utc_datetime",
      label: "To UTC datetime",
      description: "Convert a delay or timezone-qualified datetime to a UTC ISO8601 datetime",
      module: Zaq.Agent.Tools.Workflow.ToUtcDateTime
    },
    %{
      key: "workflow.schedule_action",
      label: "Schedule action",
      description: "Create or update a pending scheduled action by schedule id",
      module: Zaq.Agent.Tools.Workflow.ScheduleAction
    },
    %{
      key: "workflow.dispatch_event",
      label: "Dispatch event",
      description:
        "Dispatch a workflow event to the Engine node, forwarding prior step outputs plus any extra input fields",
      module: Zaq.Agent.Tools.Workflow.DispatchEvent
    },
    %{
      key: "web.browsing",
      label: "Web browsing",
      description:
        "Drive a real headless browser with full JavaScript support (Google Forms, SPAs): open a " <>
          "URL, snapshot to get element refs, then fill/click/select by ref, scroll buttons into " <>
          "view before clicking, and verify submission via the url command (one command per call; " <>
          "snapshot before interacting; a click's success does not prove the effect landed)",
      module: Zaq.Agent.Tools.Web.Browsing
    },
    %{
      key: "advanced.lua_eval",
      label: "Lua eval",
      description: "Evaluate Lua code in a sandbox",
      module: Jido.Tools.LuaEval
    }
  ]

  @spec tools() :: [descriptor()]
  def tools, do: @tools

  @spec keys() :: [String.t()]
  def keys, do: Enum.map(@tools, & &1.key)

  @spec valid_tool_key?(String.t()) :: boolean()
  def valid_tool_key?(tool_key) when is_binary(tool_key),
    do: native_tool_key?(tool_key) or match?({:ok, _}, ActionCatalog.resolve_reference(tool_key))

  def valid_tool_key?(_), do: false

  @doc "Validates selection keys without disclosing whether a referenced Action is live."
  def validate_tool_keys(%Changeset{data: data} = changeset, field) do
    keys = Changeset.get_field(changeset, field) || []
    saved = MapSet.new(Map.get(data, field) || [])

    unknown =
      keys
      |> Enum.uniq()
      |> Enum.reject(fn key ->
        MapSet.member?(saved, key) or persistable_tool_key?(key)
      end)

    case unknown do
      [] ->
        changeset

      _ ->
        Changeset.add_error(
          changeset,
          field,
          "contains unknown tools: #{Enum.join(unknown, ", ")}"
        )
    end
  end

  @doc "Authorizes new or revoked external grants against the current actor and catalog."
  def authorize_tool_grants(
        %Changeset{valid?: false} = changeset,
        _field,
        _actor,
        _added,
        _removed
      ),
      do: changeset

  def authorize_tool_grants(%Changeset{} = changeset, field, actor, added, removed) do
    added = Enum.filter(added, &ActionCatalog.reference?/1)
    removed = Enum.filter(removed, &ActionCatalog.reference?/1)

    case authorize_external_grants(actor, added, removed) do
      :ok ->
        changeset

      {:error, :action_not_authorized} ->
        Changeset.add_error(
          changeset,
          field,
          "external Action grants require a current super administrator"
        )

      {:error, :unavailable} ->
        Changeset.add_error(changeset, field, "one or more external Actions are unavailable")
    end
  end

  defp authorize_external_grants(_actor, [], []), do: :ok
  defp authorize_external_grants(actor, [], _removed), do: BOActor.authorize_super_admin(actor)

  defp authorize_external_grants(actor, added, _removed) do
    with {:ok, actions} <- ActionCatalog.browse(actor) do
      available = MapSet.new(actions, & &1.reference)
      if Enum.all?(added, &MapSet.member?(available, &1)), do: :ok, else: {:error, :unavailable}
    end
  end

  @doc "Checks whether a key names a code-defined tool."
  def native_tool_key?(key), do: not is_nil(native_module(key))

  @doc "Recognizes a native tool key or exact Action reference without resolving availability."
  def persistable_tool_key?(key), do: native_tool_key?(key) or ActionCatalog.reference?(key)

  @doc "Returns the module registered under a native tool key, if any."
  def native_module(key) do
    case Enum.find(@tools, &(&1.key == key)) do
      %{module: module} -> module
      nil -> nil
    end
  end

  @doc "Loads the live entries for explicit catalog grants."
  def resolve_entries(keys),
    do: keys |> Enum.filter(&ActionCatalog.reference?/1) |> ActionCatalog.entries()

  @doc "Adds live grants to the request or validates an explicit tool override."
  def request_tools(server, keys, opts) do
    case Keyword.fetch(opts, :tools) do
      {:ok, selection} -> validate_selection(selection, keys, opts)
      :error -> include_entries(server, resolve_entries(keys), opts)
    end
  end

  defp validate_selection(selection, keys, opts) do
    with {:ok, tools} <- ToolRegistry.new(selection) do
      entries = for {_, %Entry{} = entry} <- tools, do: entry

      if entries == [] or entries -- resolve_entries(keys) == [],
        do: {:ok, opts},
        else: {:error, :action_not_authorized}
    end
  end

  defp include_entries(_server, [], opts), do: {:ok, opts}

  defp include_entries(server, entries, opts) do
    with {:ok, native} <- Jido.AI.list_tools(server),
         {:ok, tools} <- ToolRegistry.new(native ++ entries) do
      {:ok, Keyword.put(opts, :tools, tools)}
    end
  end

  @doc """
  Returns the subset of `keys` that are no longer registered in `@tools`.

  Useful for detecting saved tool references that became stale after a tool was removed
  from the registry.
  """
  @spec ghost_keys([String.t()]) :: [String.t()]
  def ghost_keys(keys) when is_list(keys), do: Enum.reject(keys, &valid_tool_key?/1)
  def ghost_keys(_), do: []

  @spec resolve_modules([String.t()]) ::
          {:ok, [module()]} | {:error, {:unknown_tools, [String.t()]}}
  def resolve_modules(tool_keys) when is_list(tool_keys) do
    by_key = Map.new(@tools, &{&1.key, &1.module})

    {modules, unknown} =
      tool_keys
      |> Enum.reject(&ActionCatalog.reference?/1)
      |> Enum.reduce({[], []}, fn key, {mods, missing} ->
        case Map.fetch(by_key, key) do
          {:ok, module} -> {[module | mods], missing}
          :error -> {mods, [key | missing]}
        end
      end)

    case unknown do
      [] -> {:ok, modules |> Enum.reverse() |> Enum.uniq()}
      missing -> {:error, {:unknown_tools, Enum.reverse(missing)}}
    end
  end

  def resolve_modules(_), do: {:error, {:unknown_tools, []}}

  @doc "Returns whether provider model metadata confirms, denies, or cannot determine tool support."
  @spec model_tool_capability(String.t() | nil, String.t() | nil) :: model_tool_capability()
  def model_tool_capability(provider_id, model_id)

  def model_tool_capability(provider_id, model_id)
      when provider_id in [nil, "", "custom"] or model_id in [nil, ""] do
    :unknown
  end

  def model_tool_capability(provider_id, model_id)
      when is_binary(provider_id) and is_binary(model_id) do
    provider_id |> ProviderModels.model(model_id) |> model_tool_capability()
  end

  def model_tool_capability(_provider_id, _model_id), do: :unknown

  @doc "Returns tool support from already-resolved model metadata."
  @spec model_tool_capability(map() | nil) :: model_tool_capability()
  def model_tool_capability(%{capabilities: %{tools: %{enabled: true}}}), do: :supported
  def model_tool_capability(%{capabilities: %{tools: %{enabled: false}}}), do: :unsupported
  def model_tool_capability(_model), do: :unknown

  @doc "Returns true only when provider model metadata confirms tool-calling support."
  @spec model_supports_tools?(String.t() | nil, String.t() | nil) :: boolean()
  def model_supports_tools?(provider_id, model_id) do
    model_tool_capability(provider_id, model_id) == :supported
  end
end
