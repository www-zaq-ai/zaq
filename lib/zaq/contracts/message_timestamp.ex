defmodule Zaq.Contracts.MessageTimestamp do
  @moduledoc "Presentation timestamps and their provenance for canonical messages."

  @doc "Returns the provider timestamp when present, otherwise the recorded timestamp."
  def from_message(%{provider_sent_at: %DateTime{} = time}),
    do: %{value: time, source: :provider}

  def from_message(%{inserted_at: %DateTime{} = time}),
    do: %{value: time, source: :recorded}

  def from_message(%{inserted_at: %NaiveDateTime{} = time}),
    do: %{value: time, source: :recorded}

  def from_message(_message), do: nil
end
