defmodule ZaqWeb.GatewayEnrollmentFileController do
  @moduledoc "Serves the encrypted request for an authorized Gateway enrollment operation."

  use ZaqWeb, :controller

  alias Zaq.{Event, NodeRouter}
  alias ZaqWeb.PrivateResourceResponse

  def show(conn, %{"operation_id" => operation_id}) do
    event =
      Event.new(%{operation: :download_manual_request, operation_id: operation_id}, :engine,
        actor: %{user_id: conn.assigns.current_user.id},
        opts: [action: :extension_enrollment, confidential: true]
      )

    conn = put_resp_header(conn, "cache-control", "private, no-store")

    case NodeRouter.dispatch(event).response do
      {:ok, artifact} when is_binary(artifact) ->
        PrivateResourceResponse.send(conn, %{
          name: "gateway-enrollment-request.zaq",
          mime_type: "application/octet-stream",
          content: artifact
        })

      {:error, :unauthorized} ->
        conn |> put_status(:forbidden) |> text("Access denied")

      {:error, reason} when reason in [:unsupported, :invalid_argument] ->
        conn |> put_status(:not_found) |> text("Enrollment request unavailable")

      {:error, %{code: :NOT_FOUND}} ->
        conn |> put_status(:not_found) |> text("Enrollment request unavailable")

      _ ->
        conn
        |> put_status(:service_unavailable)
        |> text("Check enrollment status and retry the download")
    end
  end
end
