defmodule Zaq.Agent.TranscriptionProviderSpecTest do
  use Zaq.DataCase, async: true

  alias Zaq.Agent.ProviderSpec
  alias Zaq.System.OperationModelConfig
  import Zaq.SystemConfigFixtures

  test "catalog metadata cannot enable a model without an installed adapter" do
    assert {:ok, model} = LLMDB.model(:openai, "whisper-1")
    assert ProviderSpec.transcription_model_supported?(model)
    model = %{model | provider: :missing_transcription_adapter}
    assert OperationModelConfig.supports?(model, :transcription)
    refute ProviderSpec.transcription_model_supported?(model)
  end

  test "transcription keeps catalog identity, configured endpoint and canonical authentication" do
    credential =
      ai_credential_fixture(%{
        provider: "openai",
        endpoint: "http://localhost:4444/v1",
        api_key: "transcription-test-key"
      })

    config = %OperationModelConfig{credential_id: credential.id, model: "gpt-4o-transcribe"}
    assert {:ok, model, opts} = ProviderSpec.operation_runtime(config, :transcription)
    assert model.provider == :openai
    assert model.id == "gpt-4o-transcribe"
    assert model.modalities == nil
    assert model.execution.transcription.supported
    assert model.base_url == credential.endpoint
    assert opts[:base_url] == credential.endpoint
    assert opts[:api_key] == "transcription-test-key"
    refute Keyword.has_key?(opts, :temperature)
    refute Keyword.has_key?(opts, :top_p)
  end

  test "missing, unsupported and unknown selections fail without a generation fallback" do
    assert {:error, :model_not_configured} =
             ProviderSpec.operation_runtime(%OperationModelConfig{}, :transcription)

    assert {:error, :model_not_configured} =
             ProviderSpec.operation_runtime(
               %OperationModelConfig{credential_id: -1, model: "whisper-1"},
               :transcription
             )

    credential = ai_credential_fixture(%{provider: "openai", api_key: "test-key"})

    for id <- ["gpt-4o", "unknown-transcription-model"] do
      assert {:error, _} =
               ProviderSpec.operation_runtime(
                 %OperationModelConfig{credential_id: credential.id, model: id},
                 :transcription
               )
    end
  end
end
