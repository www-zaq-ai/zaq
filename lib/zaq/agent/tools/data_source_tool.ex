defmodule Zaq.Agent.Tools.DataSourceTool do
  @moduledoc """
  Shared dispatch and response handling for datasource-backed agent tools.
  """

  alias Zaq.Agent.Tools.Error
  alias Zaq.Contracts.Record
  alias Zaq.Events.Helper
  alias Zaq.Events.TrustedContext

  @type on_ok :: (map() -> {:ok, map()} | {:error, String.t()})

  @spec dispatch(atom(), map(), map(), String.t(), on_ok()) :: {:ok, map()} | {:error, String.t()}
  def dispatch(action, request, context, error_prefix, on_ok \\ &default_on_ok/1)

  def dispatch(action, request, context, error_prefix, on_ok) do
    action
    |> dispatch_response(request, context)
    |> format_response(error_prefix, on_ok)
  end

  @doc "Dispatches a data-source request and returns the Channels response."
  @spec dispatch_response(atom(), map(), map()) :: term()
  def dispatch_response(action, request, context) do
    :channels
    |> Helper.build_and_dispatch_invoke_event(
      request,
      action,
      TrustedContext.event_builder_opts(context)
    )
    |> Map.fetch!(:response)
  end

  @doc "Dispatches a document update and reports an uncertain result on timeout."
  @spec update_document(Record.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def update_document(record, params, context) do
    :data_source_update_file
    |> dispatch_response(%{record: record, params: params}, context)
    |> update_result(params)
  end

  defp update_result({:ok, %{record: %Record{}}} = result, _params), do: result

  defp update_result({:ok, payload} = result, params)
       when is_map(payload) and not is_map_key(params, "path") and
              not is_map_key(params, "destination_record") and
              not is_map_key(params, "parent_id"),
       do: result

  defp update_result({:error, reason} = error, _params) do
    case reason do
      :timeout -> {:error, :update_outcome_uncertain}
      {:rpc_failed, _, :timeout} -> {:error, :update_outcome_uncertain}
      _ -> error
    end
  end

  defp update_result(_, _params), do: {:error, :invalid_update_response}

  @spec format_response(term(), String.t(), on_ok()) :: {:ok, map()} | {:error, String.t()}
  def format_response({:ok, payload}, _error_prefix, on_ok) when is_map(payload),
    do: on_ok.(payload)

  def format_response({:error, reason}, error_prefix, _on_ok) do
    {:error, "#{error_prefix}: #{Error.format(reason)}"}
  end

  def format_response(other, _error_prefix, _on_ok) do
    {:error, "Unexpected data source response: #{inspect(other)}"}
  end

  @spec put_if_present(map(), String.t(), any()) :: map()
  def put_if_present(map, _key, nil), do: map
  def put_if_present(map, key, value), do: Map.put(map, key, value)

  @spec put_many_if_present(map(), [{String.t(), any()}]) :: map()
  def put_many_if_present(map, entries) when is_map(map) and is_list(entries) do
    Enum.reduce(entries, map, fn {key, value}, acc ->
      put_if_present(acc, key, value)
    end)
  end

  @spec merge_optional(map(), map(), [atom()]) :: map()
  def merge_optional(base, params, keys)
      when is_map(base) and is_map(params) and is_list(keys) do
    Enum.reduce(keys, base, fn key, acc ->
      put_if_present(acc, Atom.to_string(key), Map.get(params, key))
    end)
  end

  @spec wrap_request(map(), String.t()) :: map()
  def wrap_request(params, provider) when is_map(params) and is_binary(provider),
    do: %{provider: provider, params: params}

  defp default_on_ok(payload), do: {:ok, payload}
end
