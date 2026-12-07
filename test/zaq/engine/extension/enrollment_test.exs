defmodule Zaq.Engine.Extension.EnrollmentTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.Enrollment
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{EnrollmentReply, ManualRequestFile}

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
