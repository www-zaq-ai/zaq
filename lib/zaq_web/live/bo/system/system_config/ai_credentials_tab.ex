defmodule ZaqWeb.Live.BO.System.SystemConfig.AICredentialsTab do
  @moduledoc """
  Tab component for the BO system configuration page.
  """
  use ZaqWeb, :html
  import ZaqWeb.Components.SearchableSelect
  alias Phoenix.LiveView.JS
  alias Zaq.Utils.Map, as: MapUtils
  alias ZaqWeb.Components.BOModal
  alias ZaqWeb.Components.DesignSystem.{Button, DeviceSignIn}

  attr :credentials, :list, required: true
  attr :ai_grants, :list, default: []
  attr :form, :any, required: true
  attr :modal, :boolean, required: true
  attr :delete_confirm_modal, :boolean, default: false
  attr :action, :atom, required: true
  attr :credential_id, :any, default: nil
  attr :provider_options, :list, required: true
  attr :oauth_behaviours, :list, required: true
  attr :device_attempt, :map, default: nil

  def panel(assigns) do
    ~H"""
    <div
      class="rounded-2xl border shadow-sm overflow-hidden"
      style="background-color: var(--zaq-surface-color-raised); border-color: var(--zaq-border-color-default);"
    >
      <div
        class="px-8 py-5 border-b flex items-center justify-between"
        style="border-color: var(--zaq-border-color-default); background-color: var(--zaq-surface-color-base);"
      >
        <div>
          <h2
            class="font-mono text-[0.95rem] font-bold"
            style="color: var(--zaq-text-color-body-default);"
          >
            AI Credentials
          </h2>
          <p
            class="font-mono text-[0.75rem] mt-0.5"
            style="color: var(--zaq-text-color-body-tertiary);"
          >
            Reusable AI provider credentials used by configured agents and RAG operations.
          </p>
        </div>
        <ZaqWeb.Components.DesignSystem.Button.button
          type="button"
          phx-click="new_ai_credential"
          variant={:primary}
          class="zaq-focus-visible"
        >
          + New credential
        </ZaqWeb.Components.DesignSystem.Button.button>
      </div>

      <div :if={@credentials == []} class="px-8 py-10 text-center">
        <p class="font-mono text-[0.85rem]" style="color: var(--zaq-text-color-body-secondary);">
          No AI credentials configured yet.
        </p>
      </div>

      <div :if={@credentials != []} class="divide-y divide-[var(--zaq-border-color-default)]">
        <button
          :for={credential <- @credentials}
          type="button"
          phx-click="edit_ai_credential"
          phx-value-id={credential.id}
          class="w-full text-left px-8 py-4 hover:bg-[var(--zaq-surface-color-base)] transition-all"
        >
          <div class="flex items-center justify-between gap-4">
            <div>
              <p
                class="font-mono text-[0.82rem] font-semibold"
                style="color: var(--zaq-text-color-body-default);"
              >
                {credential.name}
              </p>
              <p
                class="font-mono text-[0.7rem] mt-0.5"
                style="color: var(--zaq-text-color-body-secondary);"
              >
                {credential.provider}
              </p>
              <div class="mt-2 flex flex-wrap items-center gap-2">
                <span
                  class="font-mono text-[0.64rem] px-2 py-1 rounded border"
                  style="border-color: var(--zaq-border-color-default); background-color: var(--zaq-surface-color-base); color: var(--zaq-text-color-body-secondary);"
                >
                  {auth_mode_label(credential)}
                </span>
                <% {status_label, status_class} = bearer_status(credential, @ai_grants) %>
                <span class={["font-mono text-[0.64rem] px-2 py-1 rounded border", status_class]}>
                  {status_label}
                </span>
              </div>
              <p
                :if={credential.description}
                class="font-mono text-[0.7rem] mt-0.5"
                style="color: var(--zaq-text-color-body-tertiary);"
              >
                {credential.description}
              </p>
            </div>
            <span class={[
              "font-mono text-[0.64rem] px-2 py-1 rounded border",
              if(credential.sovereign,
                do: "zaq-pill--success border-[var(--zaq-border-color-success)]",
                else: "zaq-pill--elevated border-[var(--zaq-border-color-default)]"
              )
            ]}>
              {if credential.sovereign, do: "Sovereign", else: "Non-sovereign"}
            </span>
          </div>
        </button>
      </div>
    </div>

    <BOModal.form_dialog
      :if={@modal}
      id="ai-credential-modal"
      cancel_event="close_ai_credential_modal"
      title={if @action == :edit, do: "Edit AI Credential", else: "New AI Credential"}
      max_width_class="max-w-2xl"
    >
      <.form
        :if={!DeviceSignIn.in_progress?(@device_attempt)}
        id="ai-credential-form"
        for={@form}
        phx-change="validate_ai_credential"
        phx-submit="save_ai_credential"
        class="space-y-4"
      >
        <p
          :for={{msg, opts} <- Keyword.get_values(@form.errors, :base)}
          class="font-mono text-[0.72rem] border rounded-xl px-3 py-2"
          style="color: var(--zaq-text-color-body-danger); background-color: var(--zaq-surface-color-danger); border-color: var(--zaq-border-color-danger);"
        >
          {translate_error({msg, opts})}
        </p>

        <div class="grid grid-cols-2 gap-4">
          <div>
            <label
              class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
              style="color: var(--zaq-text-color-body-secondary);"
            >
              Name
            </label>
            <input
              type="text"
              name="ai_credential[name]"
              value={@form[:name].value}
              class="w-full zaq-control-text"
            />
            <p
              :for={{msg, opts} <- @form[:name].errors}
              class="font-mono text-[0.72rem] mt-1.5"
              style="color: var(--zaq-text-color-body-danger);"
            >
              {translate_error({msg, opts})}
            </p>
          </div>
          <div>
            <label
              class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
              style="color: var(--zaq-text-color-body-secondary);"
            >
              Provider
            </label>
            <.searchable_select
              id="ai-credential-provider-select"
              name="ai_credential[provider]"
              value={@form[:provider].value}
              options={@provider_options}
              placeholder="Search providers..."
              empty_label="Select a provider..."
            />
            <p
              :for={{msg, opts} <- @form[:provider].errors}
              class="font-mono text-[0.72rem] mt-1.5"
              style="color: var(--zaq-text-color-body-danger);"
            >
              {translate_error({msg, opts})}
            </p>
          </div>
        </div>

        <div>
          <label
            class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
            style="color: var(--zaq-text-color-body-secondary);"
          >
            Endpoint URL
          </label>
          <input
            type="text"
            name="ai_credential[endpoint]"
            value={@form[:endpoint].value}
            class="w-full zaq-control-text"
          />
          <p
            :for={{msg, opts} <- @form[:endpoint].errors}
            class="font-mono text-[0.72rem] mt-1.5"
            style="color: var(--zaq-text-color-body-danger);"
          >
            {translate_error({msg, opts})}
          </p>
        </div>

        <div>
          <label
            class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
            style="color: var(--zaq-text-color-body-secondary);"
          >
            Auth mode
          </label>
          <input
            :if={oauth_only_provider?(@form)}
            type="hidden"
            name="ai_credential[auth_mode]"
            value="oauth2"
          />
          <div class="relative">
            <select
              name="ai_credential[auth_mode]"
              disabled={oauth_only_provider?(@form)}
              class="w-full zaq-control-select"
            >
              <option
                :if={not oauth_only_provider?(@form)}
                value="api_key"
                selected={auth_mode(@form) == "api_key"}
              >
                API key
              </option>
              <option value="oauth2" selected={auth_mode(@form) == "oauth2"}>OAuth2</option>
              <option
                :if={not oauth_only_provider?(@form)}
                value="none"
                selected={auth_mode(@form) == "none"}
              >
                No authentication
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
              <path
                stroke-linecap="round"
                stroke-linejoin="round"
                stroke-width="2"
                d="M19 9l-7 7-7-7"
              />
            </svg>
          </div>
          <p
            class="font-mono text-[0.7rem] mt-1.5"
            style="color: var(--zaq-text-color-body-tertiary);"
          >
            <%= if oauth_only_provider?(@form) do %>
              OpenAI Codex uses ChatGPT subscription OAuth2 and does not accept API keys.
            <% else %>
              Choose the authentication this endpoint requires. No authentication sends requests without credentials.
            <% end %>
          </p>
        </div>

        <div :if={auth_mode(@form) == "oauth2"}>
          <label
            class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
            style="color: var(--zaq-text-color-body-secondary);"
          >
            OAuth behaviour
          </label>
          <div class="relative">
            <select
              name="ai_credential[oauth_behaviour]"
              class="w-full zaq-control-select"
            >
              <option
                :for={behaviour <- @oauth_behaviours}
                value={behaviour.id}
                selected={oauth_behaviour(@form) == behaviour.id}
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
              <path
                stroke-linecap="round"
                stroke-linejoin="round"
                stroke-width="2"
                d="M19 9l-7 7-7-7"
              />
            </svg>
          </div>
          <p
            :for={behaviour <- @oauth_behaviours}
            :if={oauth_behaviour(@form) == behaviour.id}
            class="font-mono text-[0.7rem] mt-1.5"
            style="color: var(--zaq-text-color-body-tertiary);"
          >
            {behaviour.description}
          </p>
        </div>

        <div :if={auth_mode(@form) != "none"}>
          <label
            class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
            style="color: var(--zaq-text-color-body-secondary);"
          >
            Personal credentials
          </label>
          <div class="relative">
            <select
              name="ai_credential[personal_credential_policy]"
              class="w-full zaq-control-select"
            >
              <option
                value="disabled"
                selected={@form[:personal_credential_policy].value in [:disabled, "disabled"]}
              >
                Disabled — everyone uses the global credential
              </option>
              <option
                value="optional"
                selected={@form[:personal_credential_policy].value in [:optional, "optional"]}
              >
                Optional — People may use their own credential
              </option>
              <option
                value="required"
                selected={@form[:personal_credential_policy].value in [:required, "required"]}
              >
                Required for People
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
              <path
                stroke-linecap="round"
                stroke-linejoin="round"
                stroke-width="2"
                d="M19 9l-7 7-7-7"
              />
            </svg>
          </div>
          <p
            class="font-mono text-[0.7rem] mt-1.5"
            style="color: var(--zaq-text-color-body-tertiary);"
          >
            Disabled and optional require a usable global credential. Required allows People to authenticate without one.
          </p>
          <p
            :if={@form[:personal_credential_policy].value in [:required, "required"]}
            class="font-mono text-[0.7rem] border rounded-xl px-3 py-2 mt-2"
            style="color: var(--zaq-text-color-body-warning); background-color: var(--zaq-surface-color-warning); border-color: var(--zaq-border-color-warning);"
          >
            Without a global credential, BO, anonymous, system, and other non-Person executions will fail.
          </p>
        </div>

        <div :if={auth_mode(@form) == "api_key" and not oauth_only_provider?(@form)}>
          <label
            class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
            style="color: var(--zaq-text-color-body-secondary);"
          >
            API Key
          </label>
          <div class="relative">
            <input
              type="text"
              id="ai-credential-api-key-input"
              name="ai_credential[api_key]"
              value={@form[:api_key].value}
              autocomplete="off"
              style="-webkit-text-security: disc;"
              class="w-full zaq-control-text zaq-control-secret"
            />
            <button
              type="button"
              id="ai-credential-api-key-show"
              phx-click={
                JS.remove_attribute("style", to: "#ai-credential-api-key-input")
                |> JS.add_class("hidden", to: "#ai-credential-api-key-show")
                |> JS.remove_class("hidden", to: "#ai-credential-api-key-hide")
              }
              class="absolute inset-y-0 right-0 flex items-center px-3 hover:text-[var(--zaq-text-color-body-secondary)] transition-colors"
              style="color: var(--zaq-text-color-body-tertiary);"
            >
              <svg
                xmlns="http://www.w3.org/2000/svg"
                fill="none"
                viewBox="0 0 24 24"
                stroke-width="1.5"
                stroke="currentColor"
                class="w-4 h-4"
              >
                <path
                  stroke-linecap="round"
                  stroke-linejoin="round"
                  d="M2.036 12.322a1.012 1.012 0 0 1 0-.639C3.423 7.51 7.36 4.5 12 4.5c4.638 0 8.573 3.007 9.963 7.178.07.207.07.431 0 .639C20.577 16.49 16.64 19.5 12 19.5c-4.638 0-8.573-3.007-9.963-7.178Z"
                /><path
                  stroke-linecap="round"
                  stroke-linejoin="round"
                  d="M15 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0Z"
                />
              </svg>
            </button>
            <button
              type="button"
              id="ai-credential-api-key-hide"
              phx-click={
                JS.set_attribute({"style", "-webkit-text-security: disc;"},
                  to: "#ai-credential-api-key-input"
                )
                |> JS.remove_class("hidden", to: "#ai-credential-api-key-show")
                |> JS.add_class("hidden", to: "#ai-credential-api-key-hide")
              }
              class="hidden absolute inset-y-0 right-0 flex items-center px-3 hover:text-[var(--zaq-text-color-body-secondary)] transition-colors"
              style="color: var(--zaq-text-color-body-tertiary);"
            >
              <svg
                xmlns="http://www.w3.org/2000/svg"
                fill="none"
                viewBox="0 0 24 24"
                stroke-width="1.5"
                stroke="currentColor"
                class="w-4 h-4"
              >
                <path
                  stroke-linecap="round"
                  stroke-linejoin="round"
                  d="M3.98 8.223A10.477 10.477 0 0 0 1.934 12C3.226 16.338 7.244 19.5 12 19.5c.993 0 1.953-.138 2.863-.395M6.228 6.228A10.451 10.451 0 0 1 12 4.5c4.756 0 8.773 3.162 10.065 7.498a10.522 10.522 0 0 1-4.293 5.774M6.228 6.228 3 3m3.228 3.228 3.65 3.65m7.894 7.894L21 21m-3.228-3.228-3.65-3.65m0 0a3 3 0 1 0-4.243-4.243m4.242 4.242L9.88 9.88"
                />
              </svg>
            </button>
          </div>
          <p
            :for={{msg, opts} <- @form[:api_key].errors}
            class="font-mono text-[0.72rem] mt-1.5"
            style="color: var(--zaq-text-color-body-danger);"
          >
            {translate_error({msg, opts})}
          </p>
          <p
            class="font-mono text-[0.7rem] mt-1.5"
            style="color: var(--zaq-text-color-body-tertiary);"
          >
            Leave blank when editing to retain the current key. New API-key credentials require a key.
          </p>
        </div>

        <div>
          <label
            class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
            style="color: var(--zaq-text-color-body-secondary);"
          >
            Metadata JSON
          </label>
          <textarea
            name="ai_credential[metadata]"
            rows="5"
            class="w-full zaq-control-text"
          >{metadata_json(@form[:metadata].value)}</textarea>
          <p
            :for={{msg, opts} <- @form[:metadata].errors}
            class="font-mono text-[0.72rem] mt-1.5"
            style="color: var(--zaq-text-color-body-danger);"
          >
            {translate_error({msg, opts})}
          </p>
          <p
            :if={auth_mode(@form) == "oauth2"}
            class="font-mono text-[0.7rem] mt-1.5"
            style="color: var(--zaq-text-color-body-tertiary);"
          >
            Include provider-specific OAuth2 metadata. OpenAI Codex credentials seed the ChatGPT Codex OAuth and backend defaults.
          </p>
        </div>

        <div>
          <ZaqWeb.Components.DesignSystem.Switch.switch
            name="ai_credential[sovereign]"
            checked={@form[:sovereign].value in [true, "true"]}
            label="Sovereign credential"
          />
        </div>

        <div>
          <label
            class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
            style="color: var(--zaq-text-color-body-secondary);"
          >
            Description
          </label>
          <textarea
            name="ai_credential[description]"
            rows="3"
            class="w-full zaq-control-text"
          >{@form[:description].value}</textarea>
        </div>
      </.form>

      <DeviceSignIn.device_sign_in
        :if={@device_attempt}
        id="ai-device-sign-in"
        attempt={@device_attempt}
      />

      <:actions>
        <div class="flex w-full items-center justify-between gap-3">
          <Button.button
            :if={@action == :edit and !DeviceSignIn.in_progress?(@device_attempt)}
            variant={:tertiary}
            danger
            phx-click="open_delete_ai_credential_confirm"
          >
            Delete credential
          </Button.button>

          <div class="ml-auto flex items-center gap-3">
            <Button.button
              :if={
                device_supported?(@form, @oauth_behaviours) and
                  !DeviceSignIn.in_progress?(@device_attempt)
              }
              id="ai-device-connect"
              variant={:secondary}
              type={if(@action == :new, do: "submit", else: "button")}
              form={if(@action == :new, do: "ai-credential-form")}
              name={if(@action == :new, do: "oauth_flow")}
              value={if(@action == :new, do: "device_code")}
              phx-click={if(@action == :edit, do: "connect_ai_device")}
            >Sign in with device code</Button.button>
            <Button.button
              :if={DeviceSignIn.in_progress?(@device_attempt)}
              variant={:secondary}
              phx-click="cancel_ai_device"
            >Cancel sign-in</Button.button>
            <Button.button
              :if={
                @action == :edit and auth_mode(@form) == "oauth2" and
                  !DeviceSignIn.in_progress?(@device_attempt)
              }
              variant={:secondary}
              type="button"
              phx-click="connect_ai_credential_oauth"
              phx-value-id={@credential_id}
            >
              Connect OAuth2
            </Button.button>
            <Button.button variant={:secondary} phx-click="close_ai_credential_modal">
              Cancel
            </Button.button>
            <Button.button
              :if={!DeviceSignIn.in_progress?(@device_attempt)}
              type="submit"
              form="ai-credential-form"
            >
              Save credential
            </Button.button>
          </div>
        </div>
      </:actions>

      <BOModal.confirm_dialog
        :if={@delete_confirm_modal}
        id="ai-credential-delete-confirm"
        cancel_event="cancel_delete_ai_credential"
        confirm_event="confirm_delete_ai_credential"
        title="Delete AI Credential?"
        message="This action removes the credential. Deletion is blocked if the credential is currently in use."
        confirm_label="Delete"
        cancel_label="Cancel"
      />
    </BOModal.form_dialog>
    """
  end

  defp device_supported?(form, behaviours) do
    auth_mode(form) == "oauth2" and
      Enum.any?(behaviours, fn entry ->
        entry.id == oauth_behaviour(form) and Map.get(entry, :device_code_supported, false)
      end)
  end

  defp auth_mode(form) do
    case {form[:provider].value, form[:auth_kind].value} do
      {"openai_codex", _} -> "oauth2"
      {_, "oauth2"} -> "oauth2"
      {_, "none"} -> "none"
      _ -> "api_key"
    end
  end

  defp oauth_only_provider?(form), do: form[:provider].value == "openai_codex"

  defp oauth_behaviour(form) do
    MapUtils.metadata_value(form[:metadata].value, "auth_profile") ||
      if(form[:provider].value == "openai_codex",
        do: "openai_chatgpt_codex",
        else: "standard"
      )
  end

  defp auth_mode_label(%{auth_kind: "oauth2"}), do: "OAuth2"
  defp auth_mode_label(%{auth_kind: "api_key"}), do: "API key"
  defp auth_mode_label(%{auth_kind: "none"}), do: "No authentication"
  defp auth_mode_label(_), do: "Authentication unavailable"

  defp bearer_status(credential, grants), do: bearer_grant_status(credential, grants)

  defp bearer_grant_status(%{connect_credential_id: credential_id} = credential, grants) do
    grant =
      Enum.find(grants, fn grant ->
        grant.resource_type == "connect_credential" and grant.owner_type == "org" and
          to_string(grant.credential_id) == to_string(credential_id)
      end)

    grant_status(credential, grant)
  end

  defp grant_status(credential, grant) do
    case credential.auth_kind do
      "none" ->
        {"No authentication", "zaq-pill--success border-[var(--zaq-border-color-success)]"}

      nil ->
        {"Authentication unavailable", "zaq-pill--danger border-[var(--zaq-border-color-danger)]"}

      _ ->
        configured_grant_status(credential, grant)
    end
  end

  defp configured_grant_status(credential, grant) do
    cond do
      is_nil(grant) ->
        {"No bearer grant", "zaq-pill--warning border-[var(--zaq-border-color-warning)]"}

      grant.status != "active" ->
        {"Grant #{grant.status}", "zaq-pill--danger border-[var(--zaq-border-color-danger)]"}

      expired?(grant.expires_at) ->
        {"Grant expired", "zaq-pill--danger border-[var(--zaq-border-color-danger)]"}

      is_nil(grant.expires_at) and auth_mode_label(credential) == "API key" ->
        {"API key configured", "zaq-pill--success border-[var(--zaq-border-color-success)]"}

      is_nil(grant.expires_at) ->
        {"Bearer grant active", "zaq-pill--success border-[var(--zaq-border-color-success)]"}

      true ->
        {"Bearer until #{Calendar.strftime(grant.expires_at, "%Y-%m-%d %H:%M")}",
         "zaq-pill--success border-[var(--zaq-border-color-success)]"}
    end
  end

  defp metadata_json(metadata) when is_map(metadata) do
    Jason.encode!(metadata, pretty: true)
  end

  defp metadata_json(metadata) when is_binary(metadata), do: metadata
  defp metadata_json(_), do: "{}"

  defp expired?(nil), do: false
  defp expired?(expires_at), do: DateTime.compare(expires_at, DateTime.utc_now()) != :gt
end
