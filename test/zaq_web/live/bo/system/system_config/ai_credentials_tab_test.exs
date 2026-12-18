defmodule ZaqWeb.Live.BO.System.SystemConfig.AICredentialsTabTest do
  use ExUnit.Case, async: true

  import Ecto.Changeset, only: [add_error: 3]
  import Phoenix.Component, only: [to_form: 2]
  import Phoenix.LiveViewTest

  alias Zaq.System.AIProviderCredential
  alias ZaqWeb.Live.BO.System.SystemConfig.AICredentialsTab

  test "canonical non-Codex OAuth mode selects OAuth controls instead of an API key" do
    credential = %AIProviderCredential{
      name: "OpenAI OAuth2",
      provider: "openai",
      auth_kind: "oauth2",
      endpoint: "https://api.openai.com/v1",
      metadata: %{"auth_kind" => "oauth2"},
      api_key: ""
    }

    html =
      render_panel(
        form:
          credential
          |> AIProviderCredential.changeset(%{})
          |> to_form(as: :ai_credential),
        modal: true,
        action: :new
      )

    assert html =~ ~s(value="oauth2" selected)
    assert html =~ "Choose the authentication this endpoint requires."
    assert html =~ "ai_credential[oauth_behaviour]"
    assert html =~ "Standard OAuth2"
    refute html =~ "ai-credential-api-key-input"
  end

  test "renders metadata validation errors under metadata json" do
    changeset =
      %AIProviderCredential{}
      |> AIProviderCredential.changeset(%{
        name: "Bad Metadata",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        metadata: "not-json"
      })
      |> add_error(:metadata, "is invalid")
      |> Map.put(:action, :validate)

    html =
      render_panel(
        form: to_form(changeset, as: :ai_credential),
        modal: true,
        action: :new
      )

    assert html =~ "Metadata JSON"
    assert html =~ "not-json"
    assert html =~ "is invalid"
  end

  test "credential rows label canonical OAuth and revoked grants" do
    credential = %AIProviderCredential{
      id: 101,
      connect_credential_id: 501,
      name: "OAuth Anthropic",
      provider: "anthropic",
      auth_kind: "oauth2",
      endpoint: "https://api.anthropic.com",
      api_key: "",
      metadata: %{"auth_kind" => "oauth2"}
    }

    grant = %{
      credential_id: 501,
      resource_type: "connect_credential",
      owner_type: "org",
      status: "revoked",
      expires_at: nil
    }

    html =
      render_panel(
        credentials: [credential],
        ai_grants: [grant],
        modal: false
      )

    assert html =~ "OAuth Anthropic"
    assert html =~ "OAuth2"
    assert html =~ "Grant revoked"
    assert html =~ "zaq-pill--danger border-[var(--zaq-border-color-danger)]"
  end

  test "active grants with nil expiry render active bearer status" do
    credential = %AIProviderCredential{
      id: 202,
      connect_credential_id: 502,
      name: "OpenAI Codex Active Grant",
      provider: "openai_codex",
      auth_kind: "oauth2",
      endpoint: "https://chatgpt.com/backend-api",
      api_key: "",
      metadata: %{"auth_profile" => "openai_chatgpt_codex"}
    }

    grant = %{
      credential_id: 502,
      resource_type: "connect_credential",
      owner_type: "org",
      status: "active",
      expires_at: nil
    }

    html =
      render_panel(
        credentials: [credential],
        ai_grants: [grant],
        modal: false,
        provider_options: [{"OpenAI Codex", "openai_codex"}]
      )

    assert html =~ "Bearer grant active"
    assert html =~ "zaq-pill--success border-[var(--zaq-border-color-success)]"
  end

  test "person grants do not satisfy the global AI credential badge" do
    credential = %AIProviderCredential{
      id: 203,
      connect_credential_id: 503,
      name: "OpenAI Codex Person Grant",
      provider: "openai_codex",
      auth_kind: "oauth2",
      endpoint: "https://chatgpt.com/backend-api",
      api_key: "",
      metadata: %{"auth_profile" => "openai_chatgpt_codex"}
    }

    person_grant = %{
      credential_id: 503,
      resource_type: "connect_credential",
      owner_type: "person",
      status: "active",
      expires_at: nil
    }

    html =
      render_panel(
        credentials: [credential],
        ai_grants: [person_grant],
        modal: false,
        provider_options: [{"OpenAI Codex", "openai_codex"}]
      )

    assert html =~ "No bearer grant"
    refute html =~ "Bearer grant active"
  end

  test "legacy API key fields do not satisfy the canonical global badge" do
    credential = %AIProviderCredential{
      id: 204,
      connect_credential_id: 504,
      name: "Legacy API Key",
      provider: "openai",
      auth_kind: "api_key",
      endpoint: "https://api.openai.com/v1",
      api_key: "legacy-only-key",
      metadata: %{"auth_kind" => "api_key"}
    }

    html = render_panel(credentials: [credential], ai_grants: [], modal: false)

    assert html =~ "No bearer grant"
    refute html =~ "API key configured"
  end

  test "canonical no-auth mode is selectable and does not require a bearer grant" do
    credential = %AIProviderCredential{
      id: 205,
      connect_credential_id: 505,
      name: "Local model",
      provider: "openai",
      endpoint: "https://example.test/v1",
      auth_kind: "none"
    }

    html =
      render_panel(
        credentials: [credential],
        ai_grants: [],
        modal: true,
        action: :edit,
        form: credential |> AIProviderCredential.changeset(%{}) |> to_form(as: :ai_credential)
      )

    assert html =~ ~s(value="none" selected)
    assert html =~ "No authentication"
    refute html =~ "No bearer grant"
    refute html =~ "ai-credential-api-key-input"
    refute html =~ "ai_credential[personal_credential_policy]"
  end

  test "nil metadata renders as an empty json object" do
    credential = %AIProviderCredential{
      name: "Nil Metadata",
      provider: "openai",
      endpoint: "https://api.openai.com/v1",
      metadata: nil,
      api_key: ""
    }

    html =
      render_panel(
        form:
          credential
          |> AIProviderCredential.changeset(%{})
          |> to_form(as: :ai_credential),
        modal: true,
        action: :new
      )

    assert html =~ "Metadata JSON"
    assert html =~ "{}"
  end

  test "new and edit Codex modals expose device sign-in, pending instructions and cancellation" do
    credential = %AIProviderCredential{
      name: "Codex",
      provider: "openai_codex",
      auth_kind: "oauth2",
      metadata: %{"auth_profile" => "openai_chatgpt_codex"},
      endpoint: "https://chatgpt.com/backend-api"
    }

    form = credential |> AIProviderCredential.changeset(%{}) |> to_form(as: :ai_credential)
    behaviours = Zaq.Engine.Connect.OAuth.Registry.public_entries()

    for action <- [:new, :edit] do
      html = render_panel(modal: true, action: action, form: form, oauth_behaviours: behaviours)
      assert html =~ "ai-device-connect"
      assert html =~ "Sign in with device code"
    end

    pending = %{
      status: "pending",
      challenge: %{
        type: :verification_code,
        uri: "https://auth.openai.com/codex/device",
        code: "ABCD-EFGH",
        expires_at: ~U[2026-10-09 12:15:00Z]
      }
    }

    html =
      render_panel(
        modal: true,
        action: :new,
        form: form,
        device_attempt: pending,
        oauth_behaviours: behaviours
      )

    assert html =~ "ABCD-EFGH"
    assert html =~ "Open in new tab"
    assert html =~ "cancel_ai_device"
    refute html =~ "ai-device-connect"
    refute html =~ "Save credential"
    refute html =~ "ai_credential[metadata]"
  end

  defp render_panel(assigns) do
    render_component(
      &AICredentialsTab.panel/1,
      Keyword.merge(
        [
          credentials: [],
          ai_grants: [],
          form: empty_form(),
          modal: false,
          delete_confirm_modal: false,
          action: :new,
          provider_options: [{"OpenAI", "openai"}, {"Anthropic", "anthropic"}],
          oauth_behaviours: [
            %{
              id: "standard",
              title: "Standard OAuth2",
              description: "Standards-compliant OAuth2."
            },
            %{
              id: "openai_chatgpt_codex",
              title: "OpenAI Codex / ChatGPT",
              description: "ChatGPT subscription OAuth2."
            }
          ]
        ],
        assigns
      )
    )
  end

  defp empty_form do
    to_form(%{}, as: :ai_credential)
  end
end
