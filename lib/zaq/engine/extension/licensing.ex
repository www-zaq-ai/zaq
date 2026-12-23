defmodule Zaq.Engine.Extension.Licensing do
  @moduledoc false

  alias Zaq.Engine.Extension.ActionProtocol

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    FetchLicenses,
    InspectLicense,
    LicenseDetail,
    LicenseEntitlement,
    LicenseError,
    LicenseFileResult,
    LicenseImportResult,
    LicensePage,
    LicenseParameter,
    LicenseReply,
    LicenseRequest,
    LicenseSummary,
    ListLicenses,
    UploadLicense
  }

  @artifact_limit 32_768
  @page_size 20
  @token_limit 255
  @states ~w(SCHEDULED AWAITING_ONLINE ACTIVE SUPERSEDED EXPIRED BLOCKED CONFLICT
             REPLACEMENT_PENDING)a
  @outcomes ~w(UNCHANGED STAGED ACTIVATED INVALID CONFLICT BLOCKED UNAVAILABLE OUTCOME_UNKNOWN)a
  @errors %{
    DENIED: :denied,
    UNAVAILABLE: :unavailable,
    CONFLICT: :conflict,
    INVALID: :invalid_argument,
    NOT_FOUND: :not_found,
    RATE_LIMITED: :rate_limited,
    TIME_INTEGRITY: :time_integrity,
    STALE: :stale,
    BUSY: :busy,
    UNSUPPORTED: :unsupported,
    OUTCOME_UNKNOWN: :outcome_unknown,
    NOT_BOUND: :not_bound
  }

  def timeout_ms(:fetch), do: 35_000
  def timeout_ms(:upload), do: 30_000
  def timeout_ms(_operation), do: 10_000

  def mutation?(operation), do: operation in [:upload, :fetch]

  def lost_result(operation) do
    if mutation?(operation), do: {:error, :outcome_unknown}, else: {:error, :unavailable}
  end

  def request(:upload, %{artifact: bytes})
      when is_binary(bytes) and byte_size(bytes) in 1..@artifact_limit,
      do: wrap(:upload, %UploadLicense{artifact: bytes})

  def request(:fetch, %{}), do: wrap(:fetch, %FetchLicenses{})

  def request(:list, %{} = params) do
    snapshot = params[:snapshot]
    cursor = params[:cursor]

    if optional_token?(snapshot) and (is_nil(cursor) or (not is_nil(snapshot) and token?(cursor))) do
      wrap(:list, %ListLicenses{snapshot: snapshot, cursor: cursor})
    else
      {:error, :invalid_argument}
    end
  end

  def request(:inspect, %{snapshot: snapshot, license_id: license_id}) do
    if token?(snapshot) and ActionProtocol.valid_id?(license_id) do
      wrap(:inspect, %InspectLicense{snapshot: snapshot, license_id: license_id})
    else
      {:error, :invalid_argument}
    end
  end

  def request(_, _), do: {:error, :invalid_argument}

  # Retain correlation metadata only; the upload body lives in the outgoing frame.
  def correlation(%LicenseRequest{operation: {operation, payload}}),
    do: {operation, Map.take(payload, [:license_id, :snapshot])}

  def reply(%LicenseReply{outcome: {:error, %LicenseError{code: code}}}, {kind, _}, _features),
    do: Map.fetch(@errors, code) |> error_or_lost_result(kind)

  def reply(
        %LicenseReply{outcome: {:list, %LicensePage{} = page}},
        {:list, %{snapshot: requested}},
        features
      ) do
    %{snapshot: snapshot, items: items, next_cursor: cursor} = page

    if token?(snapshot) and requested in [nil, snapshot] and optional_token?(cursor) and
         valid_page?(items) do
      {:ok,
       %{
         snapshot: snapshot,
         items: Enum.map(items, &summary/1),
         next_cursor: cursor,
         fetch_supported: :fetch in features
       }}
    else
      {:error, :invalid_reply}
    end
  end

  def reply(
        %LicenseReply{
          outcome:
            {:inspect,
             %LicenseDetail{
               snapshot: snapshot,
               item: %LicenseSummary{license_id: id} = item,
               entitlements: entitlements
             }}
        },
        {:inspect, %{snapshot: snapshot, license_id: id}},
        _features
      ) do
    if valid_summary?(item) and Enum.all?(entitlements, &valid_entitlement?/1) do
      {:ok, %{item: summary(item), entitlements: Map.new(entitlements, &entitlement/1)}}
    else
      {:error, :invalid_reply}
    end
  end

  def reply(
        %LicenseReply{outcome: {kind, %LicenseImportResult{results: results}}},
        {kind, _},
        _features
      )
      when kind in [:upload, :fetch] do
    if valid_result_count?(kind, results) and Enum.all?(results, &valid_file_result?/1) do
      {:ok, Enum.map(results, &Map.take(&1, [:license_id, :outcome]))}
    else
      lost_result(kind)
    end
  end

  def reply(_reply, {kind, _}, _features) when kind in [:upload, :fetch], do: lost_result(kind)
  def reply(_reply, _correlation, _features), do: {:error, :invalid_reply}

  defp wrap(kind, payload), do: {:ok, %LicenseRequest{operation: {kind, payload}}}

  defp error_or_lost_result({:ok, error}, _kind), do: {:error, error}
  defp error_or_lost_result(:error, kind), do: lost_result(kind)

  defp valid_result_count?(:upload, results), do: length(results) == 1
  defp valid_result_count?(:fetch, results), do: length(results) <= 2

  defp valid_file_result?(%LicenseFileResult{license_id: id, outcome: outcome}),
    do: ActionProtocol.valid_id?(id) and outcome in @outcomes

  defp valid_page?(items) do
    length(items) <= @page_size and Enum.all?(items, &valid_summary?/1) and
      Enum.count(items, &(&1.state == :ACTIVE)) <= 1 and
      Enum.uniq_by(items, & &1.license_id) == items
  end

  defp valid_summary?(%LicenseSummary{} = item) do
    ActionProtocol.valid_id?(item.license_id) and
      (is_nil(item.predecessor_id) or ActionProtocol.valid_id?(item.predecessor_id)) and
      item.state in @states and
      (item.state == :ACTIVE or not item.effective) and
      utc_seconds?(item.not_before) and utc_seconds?(item.expires_at)
  end

  defp summary(item),
    do:
      Map.take(item, [:license_id, :state, :not_before, :expires_at, :effective, :predecessor_id])

  defp utc_seconds?(seconds), do: is_integer(seconds) and seconds in 0..253_402_300_799

  defp valid_entitlement?({key, %LicenseEntitlement{version: version, parameters: parameters}}),
    do: token?(key) and version > 0 and Enum.all?(parameters, &valid_parameter?/1)

  defp valid_parameter?({key, %LicenseParameter{value: {type, value}}}),
    do: token?(key) and scalar?(type, value)

  defp valid_parameter?(_), do: false

  defp scalar?(:boolean_value, value), do: is_boolean(value)

  defp scalar?(:integer_value, value),
    do: is_integer(value) and value in -9_007_199_254_740_991..9_007_199_254_740_991

  defp scalar?(:number_value, value), do: is_float(value)
  defp scalar?(:string_value, value), do: String.valid?(value)

  defp entitlement({key, entry}) do
    {key,
     %{
       version: entry.version,
       required: entry.required,
       compatibility: entry.compatibility,
       parameters: Map.new(entry.parameters, fn {name, %{value: {_, value}}} -> {name, value} end)
     }}
  end

  defp optional_token?(value), do: is_nil(value) or token?(value)

  defp token?(value),
    do: is_binary(value) and byte_size(value) in 1..@token_limit and String.valid?(value)
end
