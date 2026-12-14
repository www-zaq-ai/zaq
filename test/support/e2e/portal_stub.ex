defmodule Zaq.E2E.PortalStub do
  @moduledoc """
  The user portal for the browser journeys: a `Req.Test` stub of `Zaq.UserPortal.Client`, so
  the real client runs without network. Each test has its own (`Zaq.E2EPw.Case` installs the
  default, reachable one); the server processes reach it through `Zaq.E2E.Sandbox`.
  """

  import Plug.Conn

  @doc """
  Stubs the portal for the calling test.

    * `offline: true` makes it answer 503, which the client reports as `:unavailable`;
    * `conflicts: [email]` makes onboarding with one of those emails answer 409.
  """
  def stub(opts \\ []) do
    offline = Keyword.get(opts, :offline, false)
    conflicts = Keyword.get(opts, :conflicts, [])
    Req.Test.stub(Zaq.UserPortal.Client, &handle(&1, offline, conflicts))
  end

  defp handle(conn, true, _conflicts), do: json(conn, 503, %{"error" => "portal offline"})

  defp handle(%{method: "GET", path_info: ["onboarding", _slug]} = conn, false, _conflicts),
    do: json(conn, 200, onboarding_metadata())

  defp handle(%{method: "POST", path_info: ["onboarding"]} = conn, false, conflicts) do
    {:ok, body, conn} = read_body(conn)

    if Jason.decode!(body)["email"] in conflicts do
      json(conn, 409, %{
        "error" => "email_already_registered",
        "message" => "A user with this email is already provisioned."
      })
    else
      json(conn, 200, %{
        "status" => "ok",
        "user" => %{"litellm_api_key" => "sk-e2e-portal-key", "litellm_user_id" => "llm-user-e2e"}
      })
    end
  end

  defp handle(conn, false, _conflicts), do: json(conn, 404, %{"error" => "not found"})

  defp json(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(data))
  end

  defp onboarding_metadata do
    %{
      "status" => "ok",
      "message" => %{
        "message" => "Free credits activated — your ZAQ portal account is ready.",
        "offer_slug" => "free",
        "plan_status" => "enabled",
        "available" => true,
        "metadata" => %{
          "title" => "Activate your free credits",
          "body" => "To create your ZAQ account...",
          "accept_label" => "Accept & activate free credits",
          "decline_label" => "Decline — continue without free credits",
          "subtitle" => "Optional · You can skip this",
          "footnote" => "Free credits can be claimed later from the dashboard.",
          "banner_text" => "Claim your $2 in free AI credits — activate your ZAQ portal account.",
          "post_accept" => %{
            "title" => "Activation email has been sent",
            "main_message" => "Verify your email within 4 hours to keep using your free credits",
            "secondary_message" =>
              "You have the option to change your email address in your user account"
          }
        }
      }
    }
  end
end
