defmodule ZaqWeb.Components.ConnectCredentialForm do
  @moduledoc """
  Reusable form for creating and editing Connect auth credentials.

  This component is shared by BO pages that manage credentials for
  data sources and system configuration.
  """

  use ZaqWeb, :html

  attr :form, :any, required: true
  attr :changeset, :any, required: true
  attr :errors, :list, default: []
  attr :submit_event, :string, required: true
  attr :change_event, :string, required: true
  attr :cancel_event, :string, required: true
  attr :id_prefix, :string, default: "connect-credential"
  attr :submit_label, :string, default: "Create"
  attr :restore_scopes_event, :string, default: nil
  attr :default_scopes_text, :string, default: ""
  attr :global_settings_path, :string, default: nil
  attr :oauth_behaviours, :list, default: []

  def credential_form(assigns) do
    ~H"""
    <.form
      for={@form}
      id="connect-credential-form"
      phx-submit={@submit_event}
      phx-change={@change_event}
      class="space-y-4"
    >
      <div>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Name
        </label>
        <input
          type="text"
          name="credential[name]"
          value={@form[:name].value}
          class="w-full zaq-control-text"
          placeholder="e.g. Google Drive OAuth"
        />
      </div>

      <div>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Provider
        </label>
        <input
          type="text"
          name="credential[provider]"
          value={@form[:provider].value}
          readonly
          class="w-full zaq-control-text"
        />
      </div>

      <div>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Request Format
        </label>
        <input
          type="text"
          name="credential[request_format]"
          value={@form[:request_format].value}
          readonly
          class="w-full zaq-control-text"
        />
      </div>

      <div>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Auth Kind
        </label>
        <div class="relative">
          <select
            name="credential[auth_kind]"
            class="w-full zaq-control-select"
          >
            <option value="oauth2" selected={auth_kind(@changeset) == "oauth2"}>oauth2</option>
            <option value="api_key" selected={auth_kind(@changeset) == "api_key"}>api_key</option>
            <option value="none" selected={auth_kind(@changeset) == "none"}>No authentication</option>
            <option value="jwt_bearer" selected={auth_kind(@changeset) == "jwt_bearer"}>
              jwt_bearer
            </option>
          </select>
          <svg
            class="pointer-events-none absolute right-2 top-1/2 h-4 w-4 -translate-y-1/2"
            fill="none"
            stroke="currentColor"
            viewBox="0 0 24 24"
            aria-hidden="true"
            style="color: var(--zaq-text-color-body-tertiary); background-color: var(--zaq-surface-color-raised);"
          >
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" />
          </svg>
        </div>
        <p
          :if={auth_kind(@changeset) == "none"}
          class="mt-1 font-mono text-[0.65rem]"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Requests using this credential will carry no authentication.
        </p>
      </div>

      <div :if={auth_kind(@changeset) == "jwt_bearer"}>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Auth Profile
        </label>
        <div class="relative">
          <select
            name="credential[metadata][auth_profile_id]"
            class="w-full zaq-control-select"
          >
            <option
              value="service_account"
              selected={jwt_profile(@changeset) == "service_account"}
            >
              service_account
            </option>
            <option
              value="domain_delegated_service_account"
              selected={jwt_profile(@changeset) == "domain_delegated_service_account"}
            >
              domain_delegated_service_account
            </option>
          </select>
          <svg
            class="pointer-events-none absolute right-2 top-1/2 h-4 w-4 -translate-y-1/2"
            fill="none"
            stroke="currentColor"
            viewBox="0 0 24 24"
            aria-hidden="true"
            style="color: var(--zaq-text-color-body-tertiary); background-color: var(--zaq-surface-color-raised);"
          >
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" />
          </svg>
        </div>
      </div>

      <div :if={auth_kind(@changeset) == "jwt_bearer"}>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Issuer
        </label>
        <input
          type="text"
          name="credential[issuer]"
          value={@form[:issuer].value}
          class="w-full zaq-control-text"
        />
      </div>

      <div :if={auth_kind(@changeset) == "jwt_bearer"}>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Key ID
        </label>
        <input
          type="text"
          name="credential[key_id]"
          value={@form[:key_id].value}
          class="w-full zaq-control-text"
        />
      </div>

      <div :if={auth_kind(@changeset) == "jwt_bearer"}>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Private Key
        </label>
        <.secret_input
          id={"#{@id_prefix}-private-key"}
          name="credential[private_key]"
          value={@form[:private_key].value}
          placeholder="••••••••"
          input_class="w-full zaq-control-text zaq-control-secret"
          button_class="zaq-control-secret-toggle"
        />
      </div>

      <div :if={
        auth_kind(@changeset) == "jwt_bearer" &&
          jwt_profile(@changeset) == "domain_delegated_service_account"
      }>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Subject
        </label>
        <input
          type="text"
          name="credential[metadata][subject]"
          value={jwt_subject(@form[:metadata].value)}
          class="w-full zaq-control-text"
        />
      </div>

      <div :if={auth_kind(@changeset) == "oauth2" and @oauth_behaviours != []}>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          OAuth behaviour
        </label>
        <div class="relative">
          <select
            name="credential[metadata][auth_profile]"
            class="w-full zaq-control-select"
          >
            <option
              :for={behaviour <- @oauth_behaviours}
              value={behaviour.id}
              selected={oauth_behaviour(@changeset) == behaviour.id}
            >
              {behaviour.title}
            </option>
          </select>
          <svg
            class="pointer-events-none absolute right-2 top-1/2 h-4 w-4 -translate-y-1/2"
            fill="none"
            stroke="currentColor"
            viewBox="0 0 24 24"
            aria-hidden="true"
            style="color: var(--zaq-text-color-body-tertiary); background-color: var(--zaq-surface-color-raised);"
          >
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" />
          </svg>
        </div>
        <p
          :for={behaviour <- @oauth_behaviours}
          :if={oauth_behaviour(@changeset) == behaviour.id}
          class="mt-1 font-mono text-[0.65rem]"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          {behaviour.description}
        </p>
      </div>

      <div :if={auth_kind(@changeset) == "oauth2"}>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Client ID
        </label>
        <input
          type="text"
          name="credential[client_id]"
          value={@form[:client_id].value}
          class="w-full zaq-control-text"
        />
      </div>

      <div :if={auth_kind(@changeset) == "oauth2"}>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          Client Secret
        </label>
        <.secret_input
          id={"#{@id_prefix}-client-secret"}
          name="credential[client_secret]"
          value={@form[:client_secret].value}
          placeholder="••••••••"
          input_class="w-full zaq-control-text zaq-control-secret"
          button_class="zaq-control-secret-toggle"
        />
      </div>

      <div :if={auth_kind(@changeset) == "oauth2"}>
        <div class="mb-2 flex items-center justify-between gap-2">
          <label
            class="font-mono text-[0.7rem] uppercase tracking-wider block"
            style="color: var(--zaq-text-color-body-tertiary);"
          >
            Scopes
          </label>
          <ZaqWeb.Components.DesignSystem.Button.button
            :if={@restore_scopes_event && @default_scopes_text != ""}
            type="button"
            phx-click={@restore_scopes_event}
            variant={:secondary}
            class="zaq-focus-visible"
          >
            Restore defaults
          </ZaqWeb.Components.DesignSystem.Button.button>
        </div>
        <textarea
          name="credential[scopes]"
          rows="3"
          class="w-full zaq-control-text"
          placeholder="drive.readonly, drive.metadata.readonly"
        ><%= scopes_input_value(@form[:scopes].value) %></textarea>
        <p class="mt-1 font-mono text-[0.65rem]" style="color: var(--zaq-text-color-body-tertiary);">
          Comma or newline separated. Defaults are loaded from the provider and can be edited.
        </p>
      </div>

      <div :if={auth_kind(@changeset) == "api_key"}>
        <label
          class="font-mono text-[0.7rem] uppercase tracking-wider mb-2 block"
          style="color: var(--zaq-text-color-body-tertiary);"
        >
          API Key
        </label>
        <.secret_input
          id={"#{@id_prefix}-api-key"}
          name="credential[api_key]"
          value={@form[:api_key].value}
          placeholder="••••••••"
          input_class="w-full zaq-control-text zaq-control-secret"
          button_class="zaq-control-secret-toggle"
        />
      </div>

      <div
        :if={@errors != []}
        class="rounded-xl border p-3"
        style="background-color: var(--zaq-surface-color-danger); border-color: var(--zaq-border-color-danger);"
      >
        <p
          :for={err <- @errors}
          class="font-mono text-[0.7rem] flex items-center gap-1.5"
          style="color: var(--zaq-text-color-body-danger);"
        >
          <span class="" style="color: var(--zaq-text-color-body-danger);">✗</span> {err}
        </p>
        <.link
          :if={
            @global_settings_path &&
              Enum.any?(@errors, &String.contains?(&1, "Global base URL"))
          }
          navigate={@global_settings_path}
          class="mt-2 inline-block font-mono text-[0.7rem] underline decoration-[var(--zaq-border-color-danger)] hover:decoration-[var(--zaq-border-color-danger)]"
          style="color: var(--zaq-text-color-body-danger);"
        >
          Open Global settings
        </.link>
      </div>

      <div class="flex justify-end gap-3 pt-2">
        <ZaqWeb.Components.DesignSystem.Button.button
          type="button"
          phx-click={@cancel_event}
          variant={:secondary}
          class="zaq-focus-visible"
        >
          Cancel
        </ZaqWeb.Components.DesignSystem.Button.button>
        <ZaqWeb.Components.DesignSystem.Button.button
          type="submit"
          variant={:primary}
          class="zaq-focus-visible"
        >
          {@submit_label}
        </ZaqWeb.Components.DesignSystem.Button.button>
      </div>
    </.form>
    """
  end

  defp auth_kind(%Ecto.Changeset{} = changeset) do
    Ecto.Changeset.get_field(changeset, :auth_kind, "oauth2")
  end

  defp auth_kind(_), do: "oauth2"

  defp jwt_profile(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.get_field(:metadata, %{})
    |> jwt_profile_from_metadata()
  end

  defp jwt_profile(_), do: "service_account"

  defp jwt_profile_from_metadata(metadata) when is_map(metadata) do
    Map.get(metadata, "auth_profile_id") ||
      Map.get(metadata, :auth_profile_id) ||
      "service_account"
  end

  defp jwt_profile_from_metadata(_), do: "service_account"

  defp jwt_subject(metadata) when is_map(metadata) do
    Map.get(metadata, "subject") || Map.get(metadata, :subject) || ""
  end

  defp jwt_subject(_), do: ""

  defp oauth_behaviour(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.get_field(:metadata, %{})
    |> oauth_behaviour_from_metadata()
  end

  defp oauth_behaviour(_), do: "standard"

  defp oauth_behaviour_from_metadata(metadata) when is_map(metadata) do
    Map.get(metadata, "auth_profile") || Map.get(metadata, :auth_profile) || "standard"
  end

  defp oauth_behaviour_from_metadata(_), do: "standard"

  defp scopes_input_value(scopes) when is_list(scopes) do
    scopes
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(", ")
  end

  defp scopes_input_value(scopes) when is_binary(scopes), do: scopes
  defp scopes_input_value(_), do: ""
end
