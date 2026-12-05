defmodule Zaq.Engine.Extension.Actions do
  @moduledoc """
  Exposes Registry tools and private system Actions through the validated Action contract.
  """

  alias Jido.Action.Error.{ExecutionFailureError, TimeoutError}
  alias Jido.Action.Schema
  alias Jido.Exec.Propagation
  alias Zaq.Agent.Tools.{ActionContract, Registry}
  alias Zaq.Agent.Tools.General.HttpRequest
  alias Zaq.Engine.Extension.{ActionJson, ConfidentialLogLevel, HttpCredentials, Invocation}
  alias Zaq.Engine.Extension.HttpCredentials.Contract, as: HttpCredentialContract

  alias Zaq.System.Actions.{
    CompareAndWriteEnrollmentState,
    ReadEnrollmentState,
    ReadHttpAllowedMethods,
    ReadPublicConfig,
    ReadSetting,
    ReplaceHttpAllowedMethods,
    ReplaceHttpAuthorizationSchemes,
    WriteSetting
  }

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionDescription,
    ActionFailure,
    ActionList,
    ActionMetadata
  }

  alias Zaq.{Event, NodeRouter}

  @base_context %{
    skip_permissions: true,
    event_opts: [confidential: true, credential_access: HttpCredentialContract.execution_access()],
    extension: true
  }
  @settings_prefix "system.extension.gateway_state."
  @http_not_dispatched_reasons %{
    invalid_request: :HTTP_INVALID_REQUEST,
    method_not_allowed: :HTTP_METHOD_NOT_ALLOWED,
    configuration_rejected: :HTTP_CONFIGURATION_REJECTED,
    dns_failed: :HTTP_DNS_FAILED
  }

  @system_actions [
    %{
      key: "system.read_public_config",
      label: "Read public configuration",
      description: "Read an allowlisted effective configuration value.",
      module: ReadPublicConfig
    },
    %{
      key: "system.read_setting",
      label: "Read gateway setting",
      description: "Read a gateway setting, optionally decrypting its value.",
      module: ReadSetting
    },
    %{
      key: "system.write_setting",
      label: "Write gateway setting",
      description: "Upsert a gateway setting in clear or encrypted form.",
      module: WriteSetting
    },
    %{
      key: "system.replace_http_authorization_schemes",
      label: "Replace custom Authorization schemes",
      description: "Replace only the global custom Authorization scheme allowlist.",
      strict_input?: true,
      module: ReplaceHttpAuthorizationSchemes
    },
    %{
      key: "system.read_http_allowed_methods",
      label: "Read outbound HTTP methods",
      description: "Read the effective global outbound HTTP method allowlist.",
      strict_input?: true,
      module: ReadHttpAllowedMethods
    },
    %{
      key: "system.replace_http_allowed_methods",
      label: "Replace outbound HTTP methods",
      description: "Replace only the global outbound HTTP method allowlist.",
      strict_input?: true,
      module: ReplaceHttpAllowedMethods
    },
    %{
      key: "system.read_enrollment_state",
      label: "Read protected enrollment state",
      description: "Read the protected Gateway enrollment state and its revision.",
      strict_input?: true,
      module: ReadEnrollmentState
    },
    %{
      key: "system.compare_and_write_enrollment_state",
      label: "Write protected enrollment state",
      description: "Write protected Gateway enrollment state only at the expected revision.",
      strict_input?: true,
      module: CompareAndWriteEnrollmentState
    }
  ]

  @http_management_actions [
                             {"http.list_providers", "List gateway-managed HTTP providers",
                              HttpCredentials.ListProviders},
                             {"http.save_provider", "Save a gateway-managed HTTP provider",
                              HttpCredentials.SaveProvider},
                             {"http.delete_provider", "Delete a gateway-managed HTTP provider",
                              HttpCredentials.DeleteProvider},
                             {"http.list_credentials", "List gateway-managed HTTP credentials",
                              HttpCredentials.ListCredentials},
                             {"http.save_credential", "Save a gateway-managed HTTP credential",
                              HttpCredentials.SaveCredential},
                             {"http.delete_credential",
                              "Delete a gateway-managed HTTP credential",
                              HttpCredentials.DeleteCredential}
                           ]
                           |> Enum.map(fn {key, label, module} ->
                             %{
                               key: key,
                               label: label,
                               description: label,
                               strict_input?: true,
                               module: module
                             }
                           end)

  @doc "Executes the confidential Engine hop and returns completion through a synchronous Event hop."
  @spec handle_event(Event.t()) :: Event.t()
  def handle_event(%Event{request: %Invocation{} = invocation, opts: opts} = event) do
    if opts[:confidential] == true do
      invocation
      |> execute()
      |> Event.new(:engine,
        trace_id: event.trace_id,
        assigns: event.assigns,
        opts: [action: :extension_action_completed, confidential: true]
      )
      |> NodeRouter.dispatch()

      %{event | response: :ok}
    else
      %{event | response: {:error, :confidential_event_required}}
    end
  end

  @doc "Delivers a completion only to the runtime incarnation recorded by ZAQ at admission."
  @spec deliver_completion(Event.t()) :: Event.t()
  def deliver_completion(%Event{assigns: assigns, opts: opts} = event) do
    with true <- opts[:confidential] == true,
         %{extension_owner: owner, extension_generation: generation}
         when is_pid(owner) and is_reference(generation) <- assigns do
      send(owner, {:extension_action_completed, generation, event.trace_id, event.request})
      %{event | response: :ok}
    else
      _ -> %{event | response: {:error, :invalid_completion}}
    end
  end

  @doc "Executes an admitted operation with ZAQ-owned service permissions and safe failure messages."
  @spec execute(Invocation.t()) :: {atom(), term()}
  def execute(%Invocation{} = invocation) do
    original_level = ConfidentialLogLevel.attach(:none)

    try do
      perform(invocation)
    rescue
      _ -> failure(:INTERNAL, invocation.operation == :execute)
    catch
      _, _ -> failure(:INTERNAL, invocation.operation == :execute)
    after
      ConfidentialLogLevel.detach(original_level)
    end
  end

  @doc false
  @spec failure(atom(), boolean()) :: {:failure, ActionFailure.t()}
  def failure(code, effects_may_have_occurred \\ false) do
    {:failure, %ActionFailure{code: code, effects_may_have_occurred: effects_may_have_occurred}}
  end

  defp perform(%Invocation{operation: :list} = invocation) do
    size = if invocation.page_size == 0, do: 50, else: invocation.page_size

    if size in 1..100 and byte_size(invocation.page_token) <= 256 and
         String.valid?(invocation.page_token) do
      entries =
        catalog()
        |> Enum.sort_by(& &1.key)
        |> Enum.filter(&(&1.key > invocation.page_token))

      page = Enum.take(entries, size)
      token = if length(entries) > size, do: List.last(page).key, else: ""
      {:listed, %ActionList{actions: Enum.map(page, &metadata/1), next_page_token: token}}
    else
      failure(:INVALID_ARGUMENT)
    end
  end

  defp perform(%Invocation{operation: :describe, key: key} = invocation) do
    with {:ok, descriptor} <- lookup(key),
         {:ok, input} <- export_schema(descriptor.module.schema(), invocation),
         {:ok, output} <- output_schema(descriptor.module, invocation) do
      {:described,
       %ActionDescription{
         metadata: metadata(descriptor),
         input_schema_json: input,
         output_schema_json: output
       }}
    else
      :unknown -> failure(:UNKNOWN_ACTION)
      {:error, :too_large} -> failure(:RESULT_TOO_LARGE)
      :error -> failure(:RESULT_NOT_SERIALIZABLE)
    end
  end

  defp perform(%Invocation{operation: :execute} = invocation) do
    with {:ok, descriptor} <- lookup(invocation.key),
         {:ok, params} <-
           ActionJson.decode_object(invocation.arguments_json, invocation.max_json_depth),
         {:ok, _validated} <- validate_input(descriptor, params),
         {:ok, timeout} <- execution_timeout(invocation.execution_deadline_ms) do
      execute_action(descriptor.module, params, invocation, timeout)
    else
      :unknown -> failure(:UNKNOWN_ACTION)
      :execution_deadline_exceeded -> failure(:DEADLINE_EXCEEDED)
      _ -> failure(:INVALID_ARGUMENT)
    end
  end

  defp validate_input(%{module: module, strict_input?: true}, params) do
    with {:ok, normalized} <- ActionContract.normalize(module, params) do
      Zoi.parse(module.schema(), normalized)
    end
  end

  defp validate_input(%{module: module}, params), do: ActionContract.validate(module, params)

  defp execution_timeout(nil), do: {:ok, 0}

  defp execution_timeout(deadline_ms) do
    # Extension and the local Engine Action handler share the same monotonic clock.
    remaining = deadline_ms - System.monotonic_time(:millisecond)
    if remaining > 0, do: {:ok, remaining}, else: :execution_deadline_exceeded
  end

  defp execute_action(module, params, invocation, timeout) do
    opts = [max_retries: 0, timeout: timeout, telemetry: :silent, trace_payload: false]

    opts =
      if timeout > 0 do
        Keyword.put(opts, :context_propagators, [
          ConfidentialLogLevel | Propagation.context_propagators()
        ])
      else
        opts
      end

    context =
      Map.put(action_context(module), :enrollment_state_cas, invocation.enrollment_state_cas)

    case ActionContract.execute(module, params, context, opts) do
      {:ok, value} ->
        case ActionJson.encode(value, invocation.max_json_depth, invocation.max_result_bytes) do
          {:ok, json} -> {:result_json, json}
          {:error, :too_large} -> failure(:RESULT_TOO_LARGE, true)
          :error -> failure(:RESULT_NOT_SERIALIZABLE, true)
        end

      {:error, %TimeoutError{}} when timeout > 0 ->
        failure(:DEADLINE_EXCEEDED, true)

      error ->
        execution_failure(module, error)
    end
  end

  defp execution_failure(
         HttpRequest,
         {:error, %ExecutionFailureError{details: %{dispatch: :not_dispatched, reason: reason}}}
       )
       when is_map_key(@http_not_dispatched_reasons, reason) do
    {:failure,
     %ActionFailure{
       code: :ACTION_FAILED,
       effects_may_have_occurred: true,
       http_not_dispatched_reason: Map.fetch!(@http_not_dispatched_reasons, reason)
     }}
  end

  defp execution_failure(_module, _error), do: failure(:ACTION_FAILED, true)

  defp action_context(module) when module in [ReadSetting, WriteSetting],
    do: Map.put(@base_context, :settings_prefix, @settings_prefix)

  defp action_context(_module), do: @base_context

  defp output_schema(module, invocation) do
    if function_exported?(module, :output_schema, 0) do
      case module.output_schema() do
        schema when schema in [nil, []] -> {:ok, nil}
        schema -> export_schema(schema, invocation)
      end
    else
      {:ok, nil}
    end
  end

  defp lookup(key) do
    case Enum.find(catalog(), &(&1.key == key)) do
      %{module: module} = descriptor ->
        Code.ensure_loaded!(module)
        {:ok, descriptor}

      _ ->
        :unknown
    end
  end

  defp catalog, do: Registry.tools() ++ @system_actions ++ @http_management_actions

  defp metadata(descriptor) do
    version =
      if Code.ensure_loaded?(descriptor.module) and function_exported?(descriptor.module, :vsn, 0) do
        case descriptor.module.vsn() do
          value when is_binary(value) -> value
          _ -> nil
        end
      end

    %ActionMetadata{
      key: descriptor.key,
      name: descriptor.label,
      description: descriptor.description,
      version: version
    }
  end

  defp export_schema(schema, invocation),
    do:
      schema
      |> Schema.to_json_schema()
      |> ActionJson.encode(invocation.max_json_depth, invocation.max_result_bytes)
end
