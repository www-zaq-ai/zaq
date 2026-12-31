defmodule Zaq.Engine.Extension.UI.Reply do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiConfirmation,
    UiManifest,
    UiOutcome,
    UiReply,
    UiTarget,
    UiView
  }

  alias Zaq.Engine.Extension.UI.{Content, Value}

  @not_executed :MUTATION_STATUS_NOT_EXECUTED
  @applied :MUTATION_STATUS_APPLIED
  @unchanged :MUTATION_STATUS_UNCHANGED
  @partial :MUTATION_STATUS_PARTIAL
  @unknown :MUTATION_STATUS_OUTCOME_UNKNOWN
  @mutation_statuses [@not_executed, @applied, @unchanged, @partial, @unknown]
  @changed_items [:ITEM_STATUS_APPLIED, :ITEM_STATUS_STAGED]
  @successful_items [:ITEM_STATUS_UNCHANGED | @changed_items]
  @failed_items [
    :ITEM_STATUS_INVALID,
    :ITEM_STATUS_CONFLICT,
    :ITEM_STATUS_BLOCKED,
    :ITEM_STATUS_UNAVAILABLE
  ]
  @unknown_item :ITEM_STATUS_OUTCOME_UNKNOWN
  @item_statuses @successful_items ++ @failed_items ++ [@unknown_item]
  @field_codes [:FIELD_CODE_REQUIRED, :FIELD_CODE_INVALID, :FIELD_CODE_TOO_LARGE]
  @error_codes [
    :ERROR_CODE_INVALID,
    :ERROR_CODE_UNSUPPORTED,
    :ERROR_CODE_STALE,
    :ERROR_CODE_BUSY,
    :ERROR_CODE_UNAVAILABLE,
    :ERROR_CODE_TOO_LARGE,
    :ERROR_CODE_DENIED,
    :ERROR_CODE_OUTCOME_UNKNOWN
  ]
  @max_items 16
  @max_fields 32

  defstruct [:receipt, :effect, :notice, fields: []]

  @type operation :: :discover | :render | :interact_read | :interact_mutation
  @type receipt :: %{status: atom(), items: [UiOutcome.t()]}
  @type t :: %__MODULE__{
          receipt: receipt() | nil,
          effect: {atom(), term()} | nil,
          notice: struct() | nil,
          fields: [UiOutcome.t()]
        }

  @doc """
  Validates a reply against the dispatched operation, retaining a valid receipt
  when its effect fails. The caller owns correlation, authorization and nested
  catalog, view and target validation.
  """
  @spec validate(UiReply.t(), operation(), keyword()) :: {:ok, t()} | {:error, atom()}
  def validate(%UiReply{} = wire, operation, scope)
      when operation in [:discover, :render, :interact_read, :interact_mutation] do
    with {:ok, receipt} <- validate_receipt(wire, operation, scope) do
      case validate_effect(wire, operation, receipt, scope) do
        :ok ->
          {:ok,
           %__MODULE__{
             receipt: receipt,
             effect: wire.outcome,
             notice: wire.notice_content,
             fields: wire.field_outcomes
           }}

        {:error, _reason} = error when not is_nil(receipt) ->
          {:ok, %__MODULE__{receipt: receipt, effect: error}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp validate_receipt(
         %{mutation_status: status, item_outcomes: items},
         :interact_mutation,
         scope
       ) do
    limit = min(Keyword.get(scope, :item_limit, @max_items), @max_items)

    if status in @mutation_statuses and valid_items?(items, limit) and
         consistent_items?(status, items) do
      {:ok, %{status: status, items: Enum.map(items, &%{&1 | field_message: nil})}}
    else
      {:error, :invalid_receipt}
    end
  end

  defp validate_receipt(%{mutation_status: nil, item_outcomes: []}, operation, _scope)
       when operation != :interact_mutation,
       do: {:ok, nil}

  defp validate_receipt(_wire, _operation, _scope), do: {:error, :invalid_receipt}

  defp valid_items?(items, limit) do
    count = Enum.count_until(items, limit + 1)

    count <= limit and Enum.all?(items, &valid_item?(&1, limit)) and
      MapSet.size(MapSet.new(items, & &1.ordinal)) == count
  end

  defp valid_item?(
         %UiOutcome{
           domain: :OUTCOME_DOMAIN_ITEM,
           binding_id: nil,
           field_code: nil,
           ordinal: ordinal,
           item_status: status
         },
         limit
       ),
       do: is_integer(ordinal) and ordinal in 1..limit and status in @item_statuses

  defp valid_item?(_item, _limit), do: false

  defp consistent_items?(_status, []), do: true

  defp consistent_items?(@applied, items) do
    Enum.all?(items, &(&1.item_status in @successful_items)) and
      Enum.any?(items, &(&1.item_status in @changed_items))
  end

  defp consistent_items?(@unchanged, items),
    do: Enum.all?(items, &(&1.item_status == :ITEM_STATUS_UNCHANGED))

  defp consistent_items?(@not_executed, items),
    do: Enum.all?(items, &(&1.item_status in @failed_items))

  defp consistent_items?(@partial, items) do
    Enum.any?(items, &(&1.item_status in @successful_items)) and
      Enum.any?(items, &(&1.item_status not in @successful_items))
  end

  defp consistent_items?(@unknown, items) do
    Enum.any?(items, &(&1.item_status == @unknown_item)) and
      Enum.all?(items, &(&1.item_status not in @successful_items))
  end

  defp validate_effect(wire, operation, receipt, scope) do
    with :ok <- validate_outcome(wire.outcome, operation, receipt, scope),
         :ok <- validate_fields(wire, receipt, scope) do
      validate_notice(wire.outcome, wire.notice_content)
    end
  end

  defp validate_outcome({:manifest, %UiManifest{}}, :discover, nil, _scope), do: :ok
  defp validate_outcome({:view, %UiView{}}, :render, nil, _scope), do: :ok

  defp validate_outcome({:error_code, code}, _operation, receipt, _scope)
       when code in @error_codes,
       do: validate_error(code, receipt)

  defp validate_outcome(outcome, operation, receipt, scope)
       when operation in [:interact_read, :interact_mutation],
       do: validate_interaction_effect(outcome, receipt, scope)

  defp validate_outcome(_outcome, _operation, _receipt, _scope), do: {:error, :invalid_effect}

  defp validate_error(:ERROR_CODE_OUTCOME_UNKNOWN, %{status: @unknown}), do: :ok

  defp validate_error(:ERROR_CODE_OUTCOME_UNKNOWN, %{status: @partial, items: items}) do
    if Enum.any?(items, &(&1.item_status == @unknown_item)),
      do: :ok,
      else: {:error, :invalid_effect}
  end

  defp validate_error(:ERROR_CODE_OUTCOME_UNKNOWN, _receipt), do: {:error, :invalid_effect}

  defp validate_error(:ERROR_CODE_STALE, %{status: status}) when status != @not_executed,
    do: {:error, :invalid_effect}

  defp validate_error(_error, _receipt), do: :ok

  defp validate_interaction_effect(nil, %{status: _status}, _scope), do: :ok
  defp validate_interaction_effect({:replacement, %UiView{}}, _receipt, _scope), do: :ok

  defp validate_interaction_effect(
         {:navigate, %UiTarget{destination: {:page_id, _}}},
         _receipt,
         _scope
       ),
       do: :ok

  defp validate_interaction_effect(
         {:drawer_open, %UiTarget{destination: {:contribution_id, _}}},
         _receipt,
         _scope
       ),
       do: :ok

  defp validate_interaction_effect({marker, false}, _receipt, _scope)
       when marker in [:ack, :close_drawer, :validation_present],
       do: {:error, :invalid_marker}

  defp validate_interaction_effect({marker, true}, _receipt, _scope)
       when marker in [:ack, :validation_present],
       do: :ok

  defp validate_interaction_effect({:close_drawer, true}, _receipt, scope) do
    if Keyword.get(scope, :drawer_open?, false), do: :ok, else: {:error, :invalid_effect}
  end

  defp validate_interaction_effect(
         {:confirmation, %UiConfirmation{} = confirmation},
         %{status: @not_executed, items: []},
         scope
       ) do
    if Keyword.get(scope, :submit) == :NO_SUBMISSION and
         not Keyword.get(scope, :read_only?, false) and
         Value.label?(confirmation.prompt) and Value.opaque_id?(confirmation.accept_handle) and
         (is_nil(confirmation.accept_label) or Value.label?(confirmation.accept_label)) do
      :ok
    else
      {:error, :invalid_effect}
    end
  end

  defp validate_interaction_effect(_outcome, _receipt, _scope), do: {:error, :invalid_effect}

  defp validate_fields(
         %{outcome: {:validation_present, true}, field_outcomes: fields},
         %{status: @not_executed, items: []},
         scope
       ) do
    count = Enum.count_until(fields, @max_fields + 1)
    binding_ids = Keyword.get(scope, :binding_ids, MapSet.new())

    if Keyword.get(scope, :submit) in [:FORM_VALUES, :FORM_FILE] and count in 1..@max_fields and
         Enum.all?(fields, &valid_field?(&1, binding_ids)) and
         Enum.all?(fields, &Value.validation_message?(&1.field_message)) and
         MapSet.size(MapSet.new(fields, & &1.binding_id)) == count do
      :ok
    else
      {:error, :invalid_validation}
    end
  end

  defp validate_fields(%{outcome: {:validation_present, true}}, _receipt, _scope),
    do: {:error, :invalid_validation}

  defp validate_fields(%{field_outcomes: []}, _receipt, _scope), do: :ok
  defp validate_fields(_wire, _receipt, _scope), do: {:error, :invalid_validation}

  defp valid_field?(
         %UiOutcome{
           domain: :OUTCOME_DOMAIN_FIELD,
           binding_id: binding_id,
           field_code: code,
           ordinal: nil,
           item_status: nil
         },
         binding_ids
       ),
       do: code in @field_codes and MapSet.member?(binding_ids, binding_id)

  defp valid_field?(_field, _binding_ids), do: false

  defp validate_notice(_outcome, nil), do: :ok

  defp validate_notice({effect, _data}, notice)
       when effect in [:replacement, :ack],
       do: Content.validate(notice, :notice, [])

  defp validate_notice(_outcome, _notice), do: {:error, :invalid_notice}
end
