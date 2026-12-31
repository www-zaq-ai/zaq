defmodule Zaq.Engine.Extension.UI.Binding do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiArgument, UiBinding, UiSelection, UiValue}
  alias Zaq.Engine.Extension.UI.{Fields, Registry, Value}

  @binding_fields [:id, :role, :required]
  @value_fields @binding_fields ++ [:value_kind, :initial, :rule_messages]
  @text_fields @value_fields ++ [:confidential, :min_utf8_bytes, :max_utf8_bytes]
  @range_fields @value_fields ++ [:confidential, :minimum, :maximum]
  @choice_fields @value_fields ++ [:options, :min_selected, :max_selected]
  @file_fields @binding_fields ++ [:extension, :max_bytes, :rule_messages]
  @constraints %{
    REQUIRED: :required,
    MIN_UTF8_BYTES: :min_utf8_bytes,
    MAX_UTF8_BYTES: :max_utf8_bytes,
    MINIMUM: :minimum,
    MAXIMUM: :maximum,
    MIN_SELECTED: :min_selected,
    MAX_SELECTED: :max_selected,
    MAX_BYTES: :max_bytes
  }
  @numeric_kinds [:UI_VALUE_KIND_NUMBER, :UI_VALUE_KIND_INTEGER, :UI_VALUE_KIND_UTC_SECONDS]
  @max_options 64
  @max_file_bytes 32_768

  @enforce_keys [:wire, :protected?]
  defstruct [:wire, :protected?]

  @type t :: %__MODULE__{wire: UiBinding.t(), protected?: boolean()}

  @doc "Validates a public parameter declaration, independently of any supplied argument."
  @spec validate_parameter(UiBinding.t()) :: :ok | {:error, :invalid_binding}
  def validate_parameter(%UiBinding{role: :BINDING_ROLE_PARAMETER} = binding) do
    with :ok <- validate_common(binding),
         true <- Value.scalar_kind?(binding.value_kind),
         true <- Fields.only?(binding, [:value_kind | @binding_fields]) do
      :ok
    else
      _invalid -> {:error, :invalid_binding}
    end
  end

  def validate_parameter(_binding), do: {:error, :invalid_binding}

  @doc "Validates an input profile and computes the protection the host must enforce."
  @spec validate(UiBinding.t(), Registry.profile(), [String.t()]) ::
          {:ok, t()} | {:error, :invalid_binding}
  def validate(%UiBinding{} = binding, profile, allowed_extensions) do
    with :ok <- validate_common(binding),
         :ok <- validate_profile(binding, profile, allowed_extensions),
         true <- valid_rules?(binding),
         {:ok, protected?} <- protection(binding, profile),
         true <- valid_initial?(binding, protected?) do
      {:ok, %__MODULE__{wire: binding, protected?: protected?}}
    else
      _invalid -> {:error, :invalid_binding}
    end
  end

  def validate(_binding, _profile, _allowed_extensions),
    do: {:error, :invalid_binding}

  defp valid_rules?(%{rule_messages: rules} = binding) do
    count = Enum.count_until(rules, map_size(@constraints) + 1)

    count <= map_size(@constraints) and MapSet.size(MapSet.new(rules, & &1.rule)) == count and
      Enum.all?(rules, fn rule ->
        field = @constraints[rule.rule]

        not is_nil(field) and Map.get(binding, field) not in [nil, false] and
          Value.validation_message?(rule.message)
      end)
  end

  @doc "Returns the first declared rule message for a typed value, without echoing the value."
  def validation_message(%__MODULE__{wire: wire}, value) do
    Enum.find_value(wire.rule_messages, fn rule ->
      if violated?(rule.rule, wire, value), do: rule.message
    end)
  end

  defp violated?(:REQUIRED, _, nil), do: true
  defp violated?(:REQUIRED, _, %UiValue{value: {:selection, %{option_ids: []}}}), do: true
  defp violated?(:REQUIRED, _, %UiValue{value: {:string_value, ""}}), do: true

  defp violated?(rule, wire, %UiValue{value: {:string_value, text}})
       when rule in [:MIN_UTF8_BYTES, :MAX_UTF8_BYTES] and is_binary(text),
       do: outside?(rule, byte_size(text), Map.fetch!(wire, @constraints[rule]))

  defp violated?(rule, wire, %UiValue{value: {:selection, %{option_ids: ids}}})
       when rule in [:MIN_SELECTED, :MAX_SELECTED] and is_list(ids),
       do:
         outside?(
           rule,
           Enum.count_until(ids, @max_options + 1),
           Map.fetch!(wire, @constraints[rule])
         )

  defp violated?(rule, wire, value) when rule in [:MINIMUM, :MAXIMUM] do
    kind = wire.value_kind

    with {:ok, {^kind, scalar}} <- Value.scalar(value),
         {:ok, limit} <- bound(Map.fetch!(wire, @constraints[rule]), kind) do
      outside?(rule, scalar, limit)
    else
      _ -> false
    end
  end

  defp violated?(:MAX_BYTES, wire, bytes) when is_binary(bytes),
    do: byte_size(bytes) > wire.max_bytes

  defp violated?(_rule, _wire, _value), do: false

  defp outside?(rule, value, limit) when rule in [:MINIMUM, :MIN_UTF8_BYTES, :MIN_SELECTED],
    do: value < limit

  defp outside?(_rule, value, limit), do: value > limit

  @doc "Checks a typed input value. The caller must enforce ordinary vs protected submission scope."
  @spec validate_value(t(), UiValue.t()) :: :ok | {:error, :invalid_value}
  def validate_value(%__MODULE__{wire: binding}, value) do
    if fits?(binding, value, binding.required == true) do
      :ok
    else
      {:error, :invalid_value}
    end
  end

  defp validate_common(binding) do
    if Value.identifier?(binding.id) and binding.required in [nil, false, true] do
      :ok
    else
      {:error, :invalid_binding}
    end
  end

  defp validate_profile(
         %UiBinding{role: :BINDING_ROLE_FILE_INPUT} = binding,
         %{binding: profile},
         allowed_extensions
       )
       when profile in [:file, :file_picker] do
    if Fields.only?(binding, @file_fields) and binding.extension in allowed_extensions and
         is_integer(binding.max_bytes) and binding.max_bytes in 1..@max_file_bytes and
         (profile == :file or binding.required == true) do
      :ok
    else
      {:error, :invalid_binding}
    end
  end

  defp validate_profile(
         %UiBinding{role: :BINDING_ROLE_VALUE_INPUT} = binding,
         %{binding: binding_profile},
         _allowed_extensions
       ) do
    if value_profile?(binding, binding_profile), do: :ok, else: {:error, :invalid_binding}
  end

  defp validate_profile(_binding, _profile, _allowed_extensions), do: {:error, :invalid_binding}

  defp value_profile?(%UiBinding{value_kind: :UI_VALUE_KIND_STRING} = binding, profile)
       when profile in [:text, :password] do
    Fields.only?(binding, @text_fields) and valid_lengths?(binding)
  end

  defp value_profile?(%UiBinding{value_kind: kind} = binding, :number)
       when kind in @numeric_kinds,
       do: Fields.only?(binding, @range_fields) and valid_range?(binding)

  defp value_profile?(%UiBinding{value_kind: :UI_VALUE_KIND_DATE} = binding, :date),
    do: Fields.only?(binding, @range_fields) and valid_range?(binding)

  defp value_profile?(%UiBinding{value_kind: :UI_VALUE_KIND_BOOLEAN} = binding, :boolean),
    do: Fields.only?(binding, [:confidential | @value_fields])

  defp value_profile?(%UiBinding{value_kind: :UI_VALUE_KIND_SELECTION} = binding, profile)
       when profile in [:single_choice, :multi_choice] do
    Fields.only?(binding, @choice_fields) and valid_choices?(binding, profile)
  end

  defp value_profile?(_binding, _profile), do: false

  defp protection(%{confidential: true}, %{protection: requirement})
       when requirement in [:required, :requested],
       do: {:ok, true}

  defp protection(_binding, %{protection: :required}), do: {:error, :invalid_binding}
  defp protection(%{confidential: flag}, _profile) when flag in [nil, false], do: {:ok, false}
  defp protection(_binding, _profile), do: {:error, :invalid_binding}

  defp valid_initial?(%{initial: nil}, _protected?), do: true
  defp valid_initial?(_binding, true), do: false
  defp valid_initial?(binding, false), do: fits?(binding, binding.initial, false)

  defp valid_lengths?(binding) do
    min = binding.min_utf8_bytes || 0
    max = binding.max_utf8_bytes || Value.max_text_bytes()

    is_integer(min) and is_integer(max) and min >= 0 and min <= max and
      max <= Value.max_text_bytes()
  end

  defp valid_range?(binding) do
    with {:ok, lower} <- bound(binding.minimum, binding.value_kind),
         {:ok, upper} <- bound(binding.maximum, binding.value_kind) do
      is_nil(lower) or is_nil(upper) or lower <= upper
    else
      :error -> false
    end
  end

  defp bound(nil, _kind), do: {:ok, nil}

  defp bound(value, kind) do
    case Value.scalar(value) do
      {:ok, {^kind, scalar}} -> {:ok, scalar}
      _invalid_bound -> :error
    end
  end

  defp valid_choices?(binding, profile) do
    count = Enum.count_until(binding.options, @max_options + 1)

    count in 1..@max_options and
      valid_cardinality?(binding.min_selected || 0, binding.max_selected, count, profile) and
      Enum.all?(binding.options, &valid_option?/1) and
      MapSet.size(MapSet.new(binding.options, & &1.id)) == count
  end

  defp valid_cardinality?(min, max, count, profile) when is_integer(min) and is_integer(max),
    do: max in 1..count and min in 0..max and (profile == :multi_choice or max == 1)

  defp valid_cardinality?(_min, _max, _count, _profile), do: false

  defp valid_option?(%UiArgument{id: id, value: %UiValue{value: {:string_value, label}}}),
    do: Value.identifier?(id) and Value.label?(label)

  defp valid_option?(_option), do: false

  defp fits?(
         %UiBinding{value_kind: :UI_VALUE_KIND_SELECTION} = binding,
         %UiValue{value: {:selection, %UiSelection{option_ids: ids}}},
         required?
       ) do
    max = binding.max_selected
    min = max(binding.min_selected || 0, if(required?, do: 1, else: 0))
    count = Enum.count_until(ids, max + 1)

    if count in min..max//1 do
      selected = MapSet.new(ids)
      options = MapSet.new(binding.options, & &1.id)
      MapSet.size(selected) == count and MapSet.subset?(selected, options)
    else
      false
    end
  end

  defp fits?(%UiBinding{value_kind: kind} = binding, value, _required?) do
    case Value.scalar(value) do
      {:ok, {^kind, scalar}} -> fits_scalar?(binding, scalar)
      _wrong_value_kind -> false
    end
  end

  defp fits_scalar?(%{value_kind: :UI_VALUE_KIND_STRING} = binding, scalar) do
    byte_size(scalar) in (binding.min_utf8_bytes || 0)..(binding.max_utf8_bytes ||
                                                           Value.max_text_bytes())
  end

  defp fits_scalar?(binding, scalar) do
    with {:ok, lower} <- bound(binding.minimum, binding.value_kind),
         {:ok, upper} <- bound(binding.maximum, binding.value_kind) do
      (is_nil(lower) or lower <= scalar) and (is_nil(upper) or scalar <= upper)
    else
      :error -> false
    end
  end
end
