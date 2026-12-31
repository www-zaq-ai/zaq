defmodule Zaq.Engine.Extension.UI.Form do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiArgument, UiFormValues, UiPayload, UiValue}
  alias Zaq.Engine.Extension.UI.Binding

  @max_bindings 32

  @enforce_keys [:submit, :bindings]
  defstruct [:submit, :bindings]

  @type submit :: :NO_SUBMISSION | :FORM_VALUES | :FORM_FILE
  @type t :: %__MODULE__{
          submit: :FORM_VALUES | :FORM_FILE,
          bindings: %{String.t() => Binding.t()}
        }
  @type submission :: nil | {:values, UiFormValues.t()} | {:file_payload, UiPayload.t()}

  @doc "Collects validated bindings from one form's descendants."
  @spec build([Binding.t()]) :: {:ok, t()} | {:error, :invalid_form}
  def build(bindings) do
    with count when count <= @max_bindings <- Enum.count_until(bindings, @max_bindings + 1),
         by_id = Map.new(bindings, &{&1.wire.id, &1}),
         true <- count == map_size(by_id),
         {:ok, mode} <- submit_mode(bindings) do
      {:ok, %__MODULE__{submit: mode, bindings: by_id}}
    else
      _invalid_form -> {:error, :invalid_form}
    end
  end

  @doc "Checks a recognized submission against the current control mode and its owner form."
  @spec validate_submission(submit(), t() | nil, submission()) ::
          :ok | {:error, atom() | {:field_errors, map()}}
  def validate_submission(:NO_SUBMISSION, _form, nil), do: :ok

  def validate_submission(
        :FORM_VALUES,
        %__MODULE__{submit: :FORM_VALUES} = form,
        {:values, %UiFormValues{} = values}
      ),
      do: validate_form_values(values, form.bindings)

  def validate_submission(
        :FORM_FILE,
        %__MODULE__{submit: :FORM_FILE} = form,
        {:file_payload, %UiPayload{} = file}
      ),
      do: validate_file(file, form.bindings)

  def validate_submission(_mode, _form, _submission), do: {:error, :wrong_submission_kind}

  defp submit_mode([%Binding{wire: %{role: :BINDING_ROLE_FILE_INPUT}}]), do: {:ok, :FORM_FILE}

  defp submit_mode(bindings) do
    if Enum.all?(bindings, &(&1.wire.role == :BINDING_ROLE_VALUE_INPUT)) do
      {:ok, :FORM_VALUES}
    else
      {:error, :invalid_form}
    end
  end

  defp validate_form_values(%{fields: ordinary, protected_text: protected}, bindings)
       when is_list(ordinary) and is_list(protected) do
    with {:ok, ids} <- unique_submission_ids(ordinary, protected),
         :ok <- declared_rules(ordinary, protected, bindings),
         :ok <- validate_entries(ordinary, bindings, &validate_ordinary/2),
         :ok <- validate_entries(protected, bindings, &validate_protected/2),
         true <-
           Enum.all?(bindings, fn {id, binding} ->
             binding.wire.required != true or MapSet.member?(ids, id)
           end) do
      :ok
    else
      false -> {:error, :missing_required_binding}
      {:error, _reason} = error -> error
    end
  end

  defp validate_form_values(_values, _bindings), do: {:error, :invalid_payload}

  defp declared_rules(ordinary, protected, bindings) do
    values = Map.new(ordinary, &{&1.id, {false, &1.value}})

    values =
      Enum.reduce(protected, values, fn payload, acc ->
        Map.put(acc, payload.binding_id, {true, %UiValue{value: {:string_value, payload.data}}})
      end)

    errors =
      for {id, %{protected?: protected?} = binding} <- bindings,
          {^protected?, value} <- [Map.get(values, id, {protected?, nil})],
          message = Binding.validation_message(binding, value),
          into: %{},
          do: {id, message}

    if map_size(errors) == 0, do: :ok, else: {:error, {:field_errors, errors}}
  end

  defp unique_submission_ids(ordinary, protected) do
    count =
      Enum.count_until(ordinary, @max_bindings + 1) +
        Enum.count_until(protected, @max_bindings + 1)

    cond do
      count > @max_bindings ->
        {:error, :too_large}

      Enum.all?(ordinary, &is_struct(&1, UiArgument)) and
          Enum.all?(protected, &is_struct(&1, UiPayload)) ->
        ids = MapSet.new(ordinary, & &1.id)
        ids = Enum.reduce(protected, ids, &MapSet.put(&2, &1.binding_id))
        check_unique_ids(ids, count)

      true ->
        {:error, :invalid_payload}
    end
  end

  defp check_unique_ids(ids, count) do
    if MapSet.size(ids) == count, do: {:ok, ids}, else: {:error, :duplicate_binding}
  end

  defp validate_entries(entries, bindings, validate) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case validate.(entry, bindings) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp validate_ordinary(%UiArgument{id: id, value: value}, bindings) do
    case Map.fetch(bindings, id) do
      {:ok, %Binding{protected?: false} = binding} -> Binding.validate_value(binding, value)
      _invalid_channel -> {:error, :invalid_payload}
    end
  end

  defp validate_protected(
         %UiPayload{binding_id: id, kind: :PAYLOAD_KIND_PROTECTED_TEXT, data: bytes},
         bindings
       )
       when is_binary(bytes) do
    with {:ok, %Binding{protected?: true} = binding} <- Map.fetch(bindings, id),
         true <- String.valid?(bytes) do
      Binding.validate_value(binding, %UiValue{value: {:string_value, bytes}})
    else
      _invalid_protected_value -> {:error, :invalid_payload}
    end
  end

  defp validate_protected(_payload, _bindings), do: {:error, :invalid_payload}

  defp validate_file(
         %UiPayload{binding_id: id, kind: :PAYLOAD_KIND_BINARY_FILE, data: bytes},
         bindings
       )
       when is_binary(bytes) and byte_size(bytes) > 0 do
    case Map.fetch(bindings, id) do
      {:ok, %Binding{wire: %{max_bytes: max_bytes}}} when byte_size(bytes) <= max_bytes ->
        :ok

      {:ok, binding} ->
        case Binding.validation_message(binding, bytes) do
          nil -> {:error, :too_large}
          message -> {:error, {:field_errors, %{id => message}}}
        end

      :error ->
        {:error, :invalid_payload}
    end
  end

  defp validate_file(_payload, _bindings), do: {:error, :invalid_payload}
end
