defmodule Zaq.Contracts do
  @moduledoc "Data contracts shared between ZAQ roles."

  use Boundary,
    top_level?: true,
    deps: [Zaq, Zaq.Accounts.People, Zaq.Accounts.Person, Zaq.Materialization.Handle],
    exports: [
      ActionInvocation,
      Citation,
      CredentialMutation,
      DocumentSelection,
      EmbeddedChunks,
      ExternalAction,
      ExternalPermission,
      MessageTimestamp,
      Record,
      Record.Provenance,
      RecordPage,
      ToolStep
    ]
end
