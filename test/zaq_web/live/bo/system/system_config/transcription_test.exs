defmodule ZaqWeb.Live.BO.System.SystemConfig.TranscriptionTest do
  use ZaqWeb.ConnCase, async: true, group: :system_model_config

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import Zaq.SystemConfigFixtures

  alias Zaq.System

  setup %{conn: conn} do
    user = admin_fixture(%{must_change_password: false})
    %{conn: init_test_session(conn, %{user_id: user.id})}
  end

  test "global panel saves and reloads the existing model selector", %{conn: conn} do
    credential = ai_credential_fixture(%{provider: "openai"})
    {:ok, view, _} = live(conn, ~p"/bo/system-config?tab=global")
    assert has_element?(view, "#transcription-model-form")

    params = %{
      "transcription_model_config" => %{
        "credential_id" => to_string(credential.id),
        "model" => "whisper-1"
      }
    }

    assert render_submit(view, "save_transcription_model", params) =~
             "Transcription model settings saved."

    assert System.get_transcription_model_config().model == "whisper-1"
    {:ok, reloaded, _} = live(conn, ~p"/bo/system-config?tab=global")
    assert render(reloaded) =~ "whisper-1"
    assert render(reloaded) =~ "transcription-model-select"
  end

  test "the existing transcription selector offers and persists Albert Whisper", %{conn: conn} do
    credential = ai_credential_fixture(%{provider: "albert"})
    {:ok, view, _} = live(conn, ~p"/bo/system-config?tab=global")

    params = %{
      "transcription_model_config" => %{
        "credential_id" => to_string(credential.id),
        "model" => "whisper-large-v3"
      }
    }

    render_change(view, "validate_transcription_model", params)

    assert has_element?(
             view,
             "#transcription-model-select li[data-select-value='whisper-large-v3']"
           )

    assert render_submit(view, "save_transcription_model", params) =~
             "Transcription model settings saved."

    assert %{credential_id: credential_id, model: "whisper-large-v3"} =
             System.get_transcription_model_config()

    assert credential_id == credential.id
  end

  test "credential change clears stale model and incompatible submissions stay unsaved", %{
    conn: conn
  } do
    credential = ai_credential_fixture(%{provider: "openai"})
    {:ok, view, _} = live(conn, ~p"/bo/system-config?tab=global")

    params = %{
      "transcription_model_config" => %{
        "credential_id" => to_string(credential.id),
        "model" => "gpt-4o"
      }
    }

    render_change(view, "validate_transcription_model", params)
    assert has_element?(view, "#transcription-model-select")
    refute has_element?(view, "#transcription-model-select li[data-select-value='gpt-4o']")
    assert has_element?(view, "#transcription-model-select li[data-select-value='whisper-1']")
    assert render_submit(view, "save_transcription_model", params) =~ "not a compatible model"
    assert System.get_transcription_model_config().model == nil
  end

  test "catalog-free transcription credentials do not offer manual entry", %{conn: conn} do
    custom = ai_credential_fixture()
    {:ok, view, _} = live(conn, ~p"/bo/system-config?tab=global")

    params = %{
      "transcription_model_config" => %{
        "credential_id" => to_string(custom.id),
        "model" => "custom-transcriber"
      }
    }

    html = render_change(view, "validate_transcription_model", params)
    assert html =~ "No compatible transcription models"

    refute has_element?(
             view,
             "#transcription-model-form input[type='text'][name='transcription_model_config[model]']"
           )

    assert render_submit(view, "save_transcription_model", params) =~ "not a compatible model"
    assert System.get_transcription_model_config().credential_id == nil
  end
end
