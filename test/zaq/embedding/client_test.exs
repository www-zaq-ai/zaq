defmodule Zaq.Embedding.ClientTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Zaq.Embedding.Client
  alias Zaq.SystemConfigFixtures

  defmodule RawRateLimitAdapter do
    def run(request) do
      headers =
        case Process.get({__MODULE__, :headers}, :missing) do
          :missing -> raise "raw rate-limit headers were not configured"
          headers -> headers
        end

      owner =
        case Process.get({__MODULE__, :owner}, :missing) do
          owner when is_pid(owner) -> owner
          _ -> raise "raw rate-limit adapter owner was not configured"
        end

      send(owner, {:raw_rate_limit_request, request.url.path})

      {request,
       %Req.Response{
         status: 429,
         headers: headers,
         body: %{"error" => "rate limited"}
       }}
    end
  end

  defmodule RealHTTPStub do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      conn =
        Enum.reduce(Keyword.get(opts, :headers, []), conn, fn {k, v}, acc ->
          put_resp_header(acc, k, v)
        end)

      status = Keyword.get(opts, :status, 200)
      body = Keyword.get(opts, :body, %{})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end
  end

  setup do
    SystemConfigFixtures.seed_embedding_config(%{
      endpoint: "http://localhost",
      model: "test-model",
      dimension: 1536
    })

    :ok
  end

  describe "config readers" do
    test "reads endpoint from config" do
      assert Client.endpoint() == "http://localhost"
    end

    test "reads model from config" do
      assert Client.model() == "test-model"
    end

    test "reads dimension from config" do
      assert Client.dimension() == 1536
    end

    test "reads api_key from config" do
      SystemConfigFixtures.seed_embedding_config(%{
        endpoint: "http://localhost",
        api_key: "sk-test-key",
        model: "test-model",
        dimension: 1536
      })

      assert Client.api_key() == "sk-test-key"
    end
  end

  describe "embed/2" do
    test "returns embedding on successful response" do
      embedding = List.duplicate(0.1, 10)

      Req.Test.stub(Client, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        assert decoded["model"] == "test-model"
        assert decoded["input"] == "Hello world"

        Req.Test.json(conn, %{
          "data" => [%{"embedding" => embedding}]
        })
      end)

      assert {:ok, ^embedding} = Client.embed("Hello world")
    end

    test "allows model override via opts" do
      Req.Test.stub(Client, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        assert decoded["model"] == "custom-model"

        Req.Test.json(conn, %{
          "data" => [%{"embedding" => [0.1, 0.2]}]
        })
      end)

      assert {:ok, [0.1, 0.2]} = Client.embed("test", model: "custom-model")
    end

    test "returns error on unexpected response format" do
      Req.Test.stub(Client, fn conn ->
        Req.Test.json(conn, %{"unexpected" => "format"})
      end)

      assert {:error, "Unexpected response format:" <> _} = Client.embed("test")
    end

    test "keeps the first-vector response contract while ordered batches reject ambiguity" do
      vector = List.duplicate(0.1, Client.dimension())

      Req.Test.stub(Client, fn conn ->
        Req.Test.json(conn, %{
          "data" => [
            %{"index" => 0, "embedding" => vector},
            %{"index" => 1, "embedding" => vector}
          ]
        })
      end)

      assert {:ok, ^vector} = Client.embed("text")

      assert [%{index: 1, status: "error", error: "invalid_response"}] =
               Client.embed_batch(["text"])
    end

    test "returns error on non-200 status" do
      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_status(401)
        |> Req.Test.json(%{"error" => "unauthorized"})
      end)

      assert {:error, "API error (401):" <> _} = Client.embed("test")
    end

    test "returns rate_limited error with retry-after delay" do
      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "120")
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "rate limited"})
      end)

      assert {:error, {:rate_limited, 120, %{status: 429}}} = Client.embed("test")
    end

    test "returns rate_limited error with retry-after HTTP-date delay" do
      retry_after =
        DateTime.utc_now()
        |> DateTime.add(75, :second)
        |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", retry_after)
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "rate limited"})
      end)

      assert {:error, {:rate_limited, delay_seconds, %{status: 429}}} = Client.embed("test")
      assert delay_seconds >= 60
      assert delay_seconds <= 75
    end

    test "falls back to rate limit reset header when retry-after is missing" do
      reset_at = DateTime.utc_now() |> DateTime.to_unix() |> Kernel.+(90)

      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("x-ratelimit-reset", Integer.to_string(reset_at))
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "rate limited"})
      end)

      assert {:error, {:rate_limited, delay_seconds, %{status: 429}}} = Client.embed("test")
      assert delay_seconds >= 75
      assert delay_seconds <= 90
    end

    test "handles ratelimit-reset epoch timestamp" do
      reset_at = DateTime.utc_now() |> DateTime.to_unix() |> Kernel.+(120)

      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("ratelimit-reset", Integer.to_string(reset_at))
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "rate limited"})
      end)

      assert {:error, {:rate_limited, delay_seconds, %{status: 429}}} = Client.embed("test")
      assert delay_seconds >= 105
      assert delay_seconds <= 120
    end

    test "defaults to 60 seconds when no rate limit headers are present" do
      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "rate limited"})
      end)

      assert {:error, {:rate_limited, 60, %{status: 429}}} = Client.embed("test")
    end

    test "defaults to 60 seconds when retry-after is invalid" do
      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "not-a-date")
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "rate limited"})
      end)

      assert {:error, {:rate_limited, 60, %{status: 429}}} = Client.embed("test")
    end

    test "returns 0 delay when retry-after HTTP-date is in the past" do
      retry_after =
        DateTime.utc_now()
        |> DateTime.add(-30, :second)
        |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", retry_after)
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "rate limited"})
      end)

      assert {:error, {:rate_limited, 0, %{status: 429}}} = Client.embed("test")
    end

    test "prioritizes retry-after over x-ratelimit-reset" do
      reset_at = DateTime.utc_now() |> DateTime.to_unix() |> Kernel.+(300)

      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "7")
        |> Plug.Conn.put_resp_header("x-ratelimit-reset", Integer.to_string(reset_at))
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "rate limited"})
      end)

      assert {:error, {:rate_limited, 7, %{status: 429}}} = Client.embed("test")
    end

    test "defaults to 60 seconds when retry-after parses as :bad_date" do
      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "Sun, 06 Nov 94 08:49:37 GMT")
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "rate limited"})
      end)

      assert {:error, {:rate_limited, 60, %{status: 429}}} = Client.embed("test")
    end

    test "returns HTTP request failed when transport fails" do
      prev_req_opts = Application.get_env(:zaq, Client, [])

      on_exit(fn ->
        Application.put_env(:zaq, Client, prev_req_opts)
      end)

      Application.put_env(:zaq, Client, req_options: [])

      SystemConfigFixtures.seed_embedding_config(%{
        endpoint: unavailable_local_url(),
        api_key: "",
        model: "test-model",
        dimension: 1536
      })

      assert {:error, "HTTP request failed:" <> _} = Client.embed("test")
    end

    test "handles rate-limit headers from real HTTP response map" do
      prev_req_opts = Application.get_env(:zaq, Client, [])

      on_exit(fn ->
        Application.put_env(:zaq, Client, prev_req_opts)
      end)

      Application.put_env(:zaq, Client, req_options: [])

      {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)

      child_spec =
        {Bandit,
         plug:
           {RealHTTPStub,
            status: 429, headers: [{"retry-after", "9"}], body: %{"error" => "rate limited"}},
         scheme: :http,
         port: port}

      start_supervised!(child_spec)

      endpoint = "http://127.0.0.1:#{port}"

      SystemConfigFixtures.seed_embedding_config(%{
        endpoint: endpoint,
        api_key: "",
        model: "test-model",
        dimension: 1536
      })

      assert {:error, {:rate_limited, 9, %{status: 429}}} = Client.embed("test")
    end

    test "skips authorization header when api_key is empty" do
      Req.Test.stub(Client, fn conn ->
        auth_header = Plug.Conn.get_req_header(conn, "authorization")
        assert auth_header == []

        Req.Test.json(conn, %{
          "data" => [%{"embedding" => [0.1]}]
        })
      end)

      assert {:ok, [0.1]} = Client.embed("test")
    end

    test "includes authorization header when api_key is set" do
      SystemConfigFixtures.seed_embedding_config(%{
        endpoint: "http://localhost",
        api_key: "sk-test-key",
        model: "test-model",
        dimension: 1536
      })

      Req.Test.stub(Client, fn conn ->
        [auth] = Plug.Conn.get_req_header(conn, "authorization")
        assert auth == "Bearer sk-test-key"

        Req.Test.json(conn, %{
          "data" => [%{"embedding" => [0.1]}]
        })
      end)

      assert {:ok, [0.1]} = Client.embed("test")
    end
  end

  describe "raw rate-limit headers" do
    setup do
      previous_config = Application.fetch_env(:zaq, Client)

      on_exit(fn ->
        case previous_config do
          {:ok, config} -> Application.put_env(:zaq, Client, config)
          :error -> Application.delete_env(:zaq, Client)
        end
      end)

      Application.put_env(:zaq, Client,
        req_options: [
          adapter: RawRateLimitAdapter,
          retry: false,
          redirect: false,
          http_errors: :return
        ]
      )

      :ok
    end

    test "skips malformed entries and uses the first value of the preferred mixed-case header" do
      headers = [
        :malformed_entry,
        {"X-Other", "1"},
        {"rEtRy-AfTeR", ["7", "99"]},
        {"ratelimit-reset", ["31"]}
      ]

      assert [
               %{
                 index: 1,
                 status: "error",
                 error: "rate_limited",
                 http_status: 429,
                 retry_after_seconds: 7
               },
               %{
                 index: 2,
                 status: "not_attempted",
                 error: "rate_limited",
                 retry_after_seconds: 7
               }
             ] = raw_rate_limit(headers, ["first", "second"])

      assert_receive {:raw_rate_limit_request, "/embeddings"}
      refute_receive {:raw_rate_limit_request, _path}, 0
    end

    test "defaults when the response header collection is unavailable" do
      assert [
               %{
                 index: 1,
                 status: "error",
                 error: "rate_limited",
                 http_status: 429,
                 retry_after_seconds: 60
               }
             ] = raw_rate_limit(:unavailable, ["first"])
    end

    property "trims direct retry-after seconds and prefers them to reset" do
      check all(
              delay_seconds <- integer(0..3600),
              prefix_spaces <- integer(0..3),
              suffix_spaces <- integer(0..3),
              max_runs: 25
            ) do
        retry_after =
          String.duplicate(" ", prefix_spaces) <>
            Integer.to_string(delay_seconds) <>
            String.duplicate(" ", suffix_spaces)

        assert [
                 %{
                   index: 1,
                   status: "error",
                   error: "rate_limited",
                   http_status: 429,
                   retry_after_seconds: ^delay_seconds
                 }
               ] =
                 raw_rate_limit(
                   %{"retry-after" => retry_after, "x-ratelimit-reset" => ["5000"]},
                   ["first"]
                 )
      end
    end
  end

  defp raw_rate_limit(headers, inputs) do
    Process.put({RawRateLimitAdapter, :headers}, headers)
    Process.put({RawRateLimitAdapter, :owner}, self())

    try do
      Client.embed_batch(inputs)
    after
      Process.delete({RawRateLimitAdapter, :headers})
      Process.delete({RawRateLimitAdapter, :owner})
    end
  end

  defp unavailable_local_url do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    "http://127.0.0.1:#{port}"
  end
end
