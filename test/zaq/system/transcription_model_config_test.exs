defmodule Zaq.System.TranscriptionModelConfigTest do
  use Zaq.DataCase, async: true, group: :system_model_config
  use ExUnitProperties

  alias Zaq.Agent.ProviderSpec
  alias Zaq.Engine.Api
  alias Zaq.Event
  alias Zaq.System
  alias Zaq.System.OperationModelConfig

  import Zaq.AccountsFixtures
  import Zaq.SystemConfigFixtures

  test "global transcription pair is independent, atomic and protects its credential" do
    refute System.model_config_initialized?(:transcription)
    assert %{credential_id: nil, model: nil} = System.get_transcription_model_config()
    assert {:error, _} = System.save_transcription_model_config(%{model: "partial"})

    credential = ai_credential_fixture(%{provider: "openai"})

    assert {:ok, config} =
             System.save_transcription_model_config(%{
               credential_id: credential.id,
               model: "whisper-1",
               temperature: 1.5
             })

    assert config == System.get_transcription_model_config()
    assert System.model_config_initialized?(:transcription)
    assert System.get_config("global.transcription.model") == "whisper-1"
    assert System.get_config("global.transcription.temperature") == nil
    assert System.get_decision_model_config().credential_id == nil
    assert {:error, _} = System.delete_ai_provider_credential(credential)

    assert {:error, _} = System.save_transcription_model_config(%{model: "gpt-4o"})
    assert System.get_transcription_model_config() == config

    other = ai_credential_fixture()
    assert {:error, _} = System.save_transcription_model_config(%{credential_id: other.id})
    assert System.get_transcription_model_config() == config

    assert {:ok, %{credential_id: nil, model: nil}} =
             System.save_transcription_model_config(%{credential_id: "", model: ""})

    assert {:ok, _} = System.delete_ai_provider_credential(credential)
  end

  test "transcription support uses execution metadata even without modalities" do
    assert OperationModelConfig.supports?(
             %{modalities: nil, execution: %{transcription: %{supported: true}}},
             :transcription
           )

    refute OperationModelConfig.supports?(%{modalities: %{input: [:audio]}}, :transcription)
  end

  test "every accepted catalog transcription pair resolves at runtime" do
    credential = ai_credential_fixture(%{provider: "openai", api_key: "test-key"})

    for model_id <- ["whisper-1", "gpt-4o-transcribe"] do
      assert {:ok, config} =
               System.save_transcription_model_config(%{
                 credential_id: credential.id,
                 model: model_id
               })

      assert {:ok, model, _opts} = ProviderSpec.operation_runtime(config, :transcription)
      assert model.provider == :openai
      assert model.id == model_id
    end
  end

  test "unsupported custom and adapter-incompatible selections preserve the saved pair" do
    supported = ai_credential_fixture(%{provider: "openai"})

    assert {:ok, saved} =
             System.save_transcription_model_config(%{
               credential_id: supported.id,
               model: "whisper-1"
             })

    custom = ai_credential_fixture()

    unavailable =
      ai_credential_fixture(%{provider: "missing_transcription_adapter", api_key: "test-key"})

    for {credential, model} <- [{custom, "custom-transcriber"}, {unavailable, "whisper-1"}] do
      assert {:error, changeset} =
               System.save_transcription_model_config(%{
                 credential_id: credential.id,
                 model: model
               })

      assert Keyword.has_key?(changeset.errors, :model)
      assert System.get_transcription_model_config() == saved
    end
  end

  property "malformed execution metadata and model names never grant transcription support" do
    check all(
            name <- string(:alphanumeric, max_length: 30),
            metadata <-
              one_of([
                constant(nil),
                boolean(),
                string(:alphanumeric, max_length: 15),
                constant(%{}),
                constant(%{transcription: nil}),
                constant(%{transcription: %{supported: "true"}}),
                constant(%{transcription: %{supported: false}})
              ])
          ) do
      refute OperationModelConfig.supports?(
               %{id: "whisper-#{name}", execution: metadata},
               :transcription
             )
    end
  end

  test "Engine saves require a current administrative BO actor" do
    credential = ai_credential_fixture(%{provider: "openai"})
    attrs = %{credential_id: credential.id, model: "whisper-1"}
    event = Event.new(%{attrs: attrs}, :engine, opts: [confidential: true])

    assert %{response: {:error, :unauthorized}} =
             Api.handle_event(event, :system_config_save_transcription_model_config, nil)

    user = user_fixture(%{must_change_password: false})

    assert %{response: {:error, :unauthorized}} =
             Api.handle_event(
               %{event | actor: %{user_id: user.id}},
               :system_config_save_transcription_model_config,
               nil
             )

    admin = user_fixture(%{role: role_fixture(%{name: "admin"}), must_change_password: false})
    event = %{event | actor: %{user_id: admin.id}}

    assert %{response: {:ok, config}} =
             Api.handle_event(event, :system_config_save_transcription_model_config, nil)

    assert config == System.get_transcription_model_config()
  end
end
