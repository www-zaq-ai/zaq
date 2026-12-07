defmodule Zaq.UserPortal.GatewayBinding do
  @moduledoc "Hands off a new Automatic Gateway enrollment after Portal confirms Connect."

  alias Zaq.Event
  alias Zaq.NodeRouter

  def healthy_for_connect?(admin_id) do
    match?(
      {:ok, %{status: :healthy}},
      dispatch(admin_id, :extension_health, %{purpose: :portal_connect})
    )
  end

  def enroll(client, admin_id, bind_token) when is_binary(bind_token) do
    with {:ok, %{status: :healthy}} <- dispatch(admin_id, :extension_health, %{}),
         {:ok, progress} <- enrollment(admin_id, :status),
         {:ok, progress} <- prepare(admin_id, progress),
         %{
           phase: :PREPARED,
           operation_id: nil,
           installation_id: nil,
           cleanup_pending: false,
           identity: %{fingerprint: fingerprint},
           portal_url: portal_url
         } <- progress,
         true <- same_portal?(portal_url),
         {:ok, %{installation_id: installation_id, token: token}} <-
           client.bind(bind_token, fingerprint) do
      start(admin_id, installation_id, token)
    else
      :existing_enrollment -> :ok
      _ -> :incomplete
    end
  end

  def enroll(_client, _admin_id, _bind_token), do: :incomplete

  defp prepare(admin_id, %{phase: :UNPREPARED}), do: enrollment(admin_id, :prepare)
  defp prepare(_admin_id, %{phase: :PREPARED} = progress), do: {:ok, progress}
  defp prepare(_admin_id, _progress), do: :existing_enrollment

  defp same_portal?(gateway_url) do
    case https_origin(gateway_url) do
      {:ok, origin} -> https_origin(Zaq.UserPortal.base_url()) == {:ok, origin}
      :error -> false
    end
  end

  defp https_origin(url) when is_binary(url) do
    case URI.new(url) do
      {:ok,
       %URI{scheme: "https", host: host, port: port, userinfo: nil, query: nil, fragment: nil}}
      when is_binary(host) and host != "" and port in 1..65_535 ->
        {:ok, {String.downcase(host), port}}

      _ ->
        :error
    end
  end

  defp https_origin(_), do: :error

  defp start(admin_id, installation_id, token) do
    operation_id = Ecto.UUID.generate()

    case enrollment(admin_id, :start, %{
           operation_id: operation_id,
           installation_id: installation_id,
           token: token
         }) do
      {:ok,
       %{
         operation_id: ^operation_id,
         installation_id: ^installation_id,
         phase: :PENDING,
         mode: :AUTOMATIC
       }} ->
        :ok

      _ ->
        :incomplete
    end
  end

  defp enrollment(admin_id, operation, params \\ %{}) do
    dispatch(admin_id, :extension_enrollment, Map.put(params, :operation, operation))
  end

  defp dispatch(admin_id, action, request) do
    request
    |> Event.new(:engine, actor: %{user_id: admin_id}, opts: [action: action, confidential: true])
    |> NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end
end
