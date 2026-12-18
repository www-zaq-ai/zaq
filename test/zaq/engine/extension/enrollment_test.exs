defmodule Zaq.Engine.Extension.EnrollmentTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.Enrollment

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    BeginManualEnrollment,
    EnrollmentError,
    EnrollmentProgress,
    EnrollmentPublicIdentity,
    EnrollmentReply,
    EnrollmentRequest,
    ManualRequestFile,
    StartEnrollment
  }

  test "imports reject invalid IDs and nonbinary artifacts" do
    assert Enrollment.request(:import_enrollment_result, %{
             operation_id: "not-a-uuid",
             artifact: "a.a.a"
           }) == {:error, :invalid_argument}

    assert Enrollment.request(:import_enrollment_result, %{
             operation_id: Ecto.UUID.generate(),
             artifact: 42
           }) == {:error, :invalid_argument}
  end

  test "unknown operations and incomplete start requests are invalid" do
    assert Enrollment.request(:unknown, %{}) == {:error, :invalid_argument}

    assert Enrollment.request(:start, %{
             operation_id: Ecto.UUID.generate(),
             installation_id: Ecto.UUID.generate()
           }) == {:error, :invalid_argument}
  end

  test "a correctly sized but malformed token is invalid" do
    params = %{
      operation_id: Ecto.UUID.generate(),
      installation_id: Ecto.UUID.generate(),
      token: "!" <> String.duplicate("A", 42)
    }

    assert byte_size(params.token) == 43
    assert Enrollment.request(:start, params) == {:error, :invalid_argument}
  end

  property "start routes forward canonical tokens and reject tokens with changed lengths" do
    check all(bytes <- binary(length: 32), max_runs: 30) do
      id = Ecto.UUID.generate()
      installation_id = Ecto.UUID.generate()
      token = Base.url_encode64(bytes, padding: false)
      params = %{operation_id: id, installation_id: installation_id, token: token}

      for {kind, message} <- [
            {:start, StartEnrollment},
            {:begin_manual, BeginManualEnrollment}
          ] do
        assert {:ok,
                %EnrollmentRequest{
                  operation:
                    {^kind,
                     %{
                       __struct__: ^message,
                       operation_id: ^id,
                       installation_id: ^installation_id,
                       token: ^token
                     }}
                }} = Enrollment.request(kind, params)

        assert Enrollment.request(kind, %{params | token: binary_part(token, 0, 42)}) ==
                 {:error, :invalid_argument}

        assert Enrollment.request(kind, %{params | token: token <> "A"}) ==
                 {:error, :invalid_argument}
      end
    end
  end

  test "unclassified top-level enrollment errors are invalid replies" do
    reply = %EnrollmentReply{
      outcome: {:error, %EnrollmentError{code: :CODE_UNSPECIFIED, retry_after_seconds: 7}}
    }

    assert Enrollment.reply(reply, {:status, %{}}, []) == {:error, :invalid_reply}
    assert Enrollment.reply(reply, [], []) == {:error, :invalid_reply}

    recognized = %EnrollmentReply{
      outcome: {:error, %EnrollmentError{code: :BUSY, retry_after_seconds: 7}}
    }

    assert Enrollment.reply(recognized, {:status, %{}}, []) ==
             {:error, %{code: :BUSY, retry_after_seconds: 7}}
  end

  test "an unset Gateway outcome is an invalid reply" do
    assert Enrollment.result(%EnrollmentReply{}) == {:error, :invalid_reply}
  end

  test "manual-ready progress requires manual mode and the negotiated feature" do
    automatic = %EnrollmentReply{
      outcome: {:progress, %EnrollmentProgress{phase: :MANUAL_REQUEST_READY, mode: :AUTOMATIC}}
    }

    assert Enrollment.reply(automatic, {:status, %{}}, [:manual]) ==
             {:error, :invalid_reply}

    manual = %EnrollmentReply{
      outcome: {:progress, %EnrollmentProgress{phase: :MANUAL_REQUEST_READY, mode: :MANUAL}}
    }

    assert {:ok,
            %{
              phase: :MANUAL_REQUEST_READY,
              mode: :MANUAL,
              manual_supported: true,
              guarded_start: false
            }} = Enrollment.reply(manual, {:status, %{}}, [:manual])

    assert Enrollment.reply(manual, {:status, %{}}, []) == {:error, :invalid_reply}
  end

  test "progress rejects malformed public identities and preserves a valid identity" do
    fingerprint = String.duplicate("a", 96)
    short_key = :binary.copy(<<0>>, 1_951)

    invalid = %EnrollmentReply{
      outcome:
        {:progress,
         %EnrollmentProgress{
           phase: :PREPARED,
           identity: %EnrollmentPublicIdentity{
             public_key: short_key,
             fingerprint: fingerprint
           }
         }}
    }

    assert Enrollment.result(invalid) == {:error, :invalid_reply}

    public_key = :binary.copy(<<0>>, 1_952)

    valid = %EnrollmentReply{
      outcome:
        {:progress,
         %EnrollmentProgress{
           phase: :PREPARED,
           identity: %EnrollmentPublicIdentity{
             public_key: public_key,
             fingerprint: fingerprint
           }
         }}
    }

    assert {:ok, %{identity: %{public_key: ^public_key, fingerprint: ^fingerprint}}} =
             Enrollment.result(valid)
  end

  test "progress rejects unclassified failures but preserves recognized ones" do
    unclassified = %EnrollmentReply{
      outcome:
        {:progress,
         %EnrollmentProgress{
           phase: :REJECTED,
           failure: %EnrollmentError{code: :CODE_UNSPECIFIED, retry_after_seconds: 7}
         }}
    }

    assert Enrollment.result(unclassified) == {:error, :invalid_reply}

    classified = %EnrollmentReply{
      outcome:
        {:progress,
         %EnrollmentProgress{
           phase: :REJECTED,
           failure: %EnrollmentError{code: :PORTAL_REJECTED, retry_after_seconds: 7}
         }}
    }

    assert {:ok,
            %{
              phase: :REJECTED,
              failure: %{code: :PORTAL_REJECTED, retry_after_seconds: 7}
            }} = Enrollment.result(classified)
  end

  test "a download can return only the correlated, bounded encrypted artifact" do
    id = Ecto.UUID.generate()
    request = {:download_manual_request, %{operation_id: id}}
    artifact = "ZAQENR01" <> :binary.copy(<<0>>, 16_428)
    reply = file_reply(id, artifact)

    assert {:ok, ^artifact} = Enrollment.reply(reply, request, [:manual])
    assert {:error, :invalid_reply} = Enrollment.reply(reply, request, [])
    assert {:error, :invalid_reply} = Enrollment.reply(reply, {:status, %{}}, [:manual])

    assert {:error, :invalid_reply} =
             Enrollment.reply(file_reply(Ecto.UUID.generate(), artifact), request, [:manual])

    assert {:error, :invalid_reply} =
             Enrollment.reply(file_reply(id, artifact <> <<0>>), request, [:manual])
  end

  test "imports enforce the raw compact signed response limit before forwarding" do
    id = Ecto.UUID.generate()
    artifact = :binary.copy("a", 12_284) <> ".a.a"
    params = %{operation_id: id, artifact: artifact}

    assert {:ok, request} = Enrollment.request(:import_enrollment_result, params)
    assert Enrollment.allowed?(request, [:manual])
    refute Enrollment.allowed?(request, [])

    assert {:error, :signed_response_too_large} =
             Enrollment.request(:import_enrollment_result, %{params | artifact: artifact <> "a"})

    for rejected <- ["a.a.a\n", <<255, 0>>] do
      assert {:error, :invalid_argument} =
               Enrollment.request(:import_enrollment_result, %{params | artifact: rejected})
    end
  end

  defp file_reply(id, artifact) do
    %EnrollmentReply{
      outcome: {:manual_request_file, %ManualRequestFile{operation_id: id, artifact: artifact}}
    }
  end
end
