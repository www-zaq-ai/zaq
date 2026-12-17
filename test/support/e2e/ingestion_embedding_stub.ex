defmodule Zaq.E2E.IngestionEmbeddingStub do
  @moduledoc false

  import Plug.Conn

  alias Zaq.Embedding.Client

  def init(opts), do: opts

  def call(conn, _opts) do
    {:ok, body, conn} = read_body(conn)
    input = body |> Jason.decode!() |> Map.fetch!("input") |> List.wrap()
    vector = List.duplicate(0.125, Client.dimension())

    data =
      input
      |> Enum.with_index()
      |> Enum.map(fn {_text, index} -> %{index: index, embedding: vector} end)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{data: data}))
  end
end
