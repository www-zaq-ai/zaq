defmodule Zaq.E2E.IngestionPDFStub do
  @moduledoc false

  alias Zaq.E2E.ProcessorState

  def run(path, _opts) do
    content =
      case ProcessorState.check_and_consume() do
        :ok -> "# PDF fixture\n\nThis document contains searchable text."
        :fail -> ""
      end

    output = Path.rootname(path) <> ".md"
    File.write!(output, content)
    {:ok, output}
  end
end
