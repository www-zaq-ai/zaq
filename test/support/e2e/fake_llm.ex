defmodule Zaq.E2E.FakeLLM do
  @moduledoc """
  A fake OpenAI-compatible LLM for the browser journeys, served on a port of its own by
  `start/0` (from `test/test_helper.exs`): `url/0`. Journeys point AI credentials at it
  (`url() <> "/v1"`).

  It detects the call type by the system prompt:

    * a retrieval prompt (`**Positive Answer:**`) gets a query struct;
    * an answering prompt gets a baseline (or `E2E_PROMPT_VARIANT_B`: tuned) answer with a
      source citation, after a `search_knowledge_base` tool call when the tool is offered;
    * `E2E_DECISION_FLOW` drives an `evaluate_decisions` tool call and reports its output.

  Jido AI's answering agent streams (SSE); retrieval doesn't: the `stream` field decides.
  A streamed answer to a message containing `E2E_DELAYED_WEBBRIDGE <n>` is held until the
  journey calls `release/1` (`pending?/1` tells whether it's held), so a journey can act while
  an answer is pending.

  `POST /v1/systemone` is a fake decision service: it answers the one request the decision
  journey sends.
  """

  use Plug.Router

  alias Zaq.TestSupport.OpenAIStub

  @decision_questions %{
    "team" => %{
      "type" => "choice",
      "instructions" => "Which team?",
      "criteria" => %{"billing" => "Payments", "support" => "Technical problems"}
    },
    "refund" => %{"type" => "boolean", "instructions" => "Is a refund requested?"},
    "urgency" => %{
      "type" => "score",
      "instructions" => "Assess urgency",
      "criteria" => ["Routine", "Critical"]
    }
  }

  plug Plug.Parsers, parsers: [:json], json_decoder: Jason
  plug :match
  plug :dispatch

  post "/v1/chat/completions" do
    fake_llm(conn)
  end

  post "/v1/systemone" do
    fake_decisions(conn)
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  @doc "Starts the server on a free port (linked to the caller)."
  def start do
    {:ok, server} =
      Bandit.start_link(plug: __MODULE__, ip: :loopback, port: 0, startup_log: false)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    :persistent_term.put({__MODULE__, :url}, "http://127.0.0.1:#{port}")
    {:ok, server}
  end

  @doc "The server's base URL."
  def url, do: :persistent_term.get({__MODULE__, :url})

  @doc "Whether the answer to the message containing `token` is held."
  def pending?(token), do: is_pid(:global.whereis_name({__MODULE__, token}))

  @doc "Releases the held answer to the message containing `token`: `:error` if none is held."
  def release(token) do
    case :global.whereis_name({__MODULE__, token}) do
      pid when is_pid(pid) ->
        send(pid, :release_e2e_llm)
        :ok

      :undefined ->
        :error
    end
  end

  defp json(conn, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(conn.status || 200, Jason.encode!(data))
  end

  defp hold_llm(token) do
    name = {__MODULE__, token}
    :yes = :global.register_name(name, self())

    try do
      receive do
        :release_e2e_llm -> :ok
      after
        60_000 -> raise "E2E LLM release timed out"
      end
    after
      :global.unregister_name(name)
    end
  end

  defp held_llm_token(%{"role" => "user", "content" => content}) when is_binary(content) do
    case Regex.run(~r/E2E_DELAYED_WEBBRIDGE \d+/, content) do
      [token] -> token
      _ -> nil
    end
  end

  defp held_llm_token(_message), do: nil

  # POST /v1/chat/completions — fake OpenAI-compatible LLM endpoint.
  # Replaces the old LLMRunnerFake behaviour now that the agent pipeline uses
  # ReqLLM directly (Jido AI + ReqLLM) rather than the LLMRunnerBehaviour.
  #
  # Detects call type by system prompt content:
  #   - Retrieval prompt contains "positive_answer" → return JSON query struct
  #   - Answering prompt does not → return baseline/tuned text with source citation
  #
  # Jido AI's answering agent uses SSE streaming; retrieval uses regular JSON.
  # We detect via the "stream" field in the request body.
  defp fake_llm(conn) do
    messages = conn.body_params |> Map.get("messages", [])
    streaming? = conn.body_params |> Map.get("stream", false)

    system_content =
      messages |> Enum.find(%{}, &(Map.get(&1, "role") == "system")) |> Map.get("content", "")

    tool_call =
      decision_tool_call(conn.body_params, messages, system_content) ||
        search_tool_call(conn.body_params, messages)

    content = tool_call || fake_llm_content(messages, system_content)

    # Retrieval must finish to publish the pending conversation to BO. Hold the
    # answer until the browser switches chats, regardless of runner speed.
    if streaming? and is_nil(tool_call) and not retrieval_call?(system_content) do
      token = Enum.find_value(messages, &held_llm_token/1)
      if token, do: hold_llm(token)
    end

    if streaming? do
      fake_llm_stream(conn, content)
    else
      json(conn, %{
        "id" => "e2e-#{System.unique_integer([:positive])}",
        "object" => "chat.completion",
        "choices" => [
          %{
            "index" => 0,
            "message" => Map.merge(%{"role" => "assistant"}, llm_delta(content)),
            "finish_reason" => if(tool_call, do: "tool_calls", else: "stop")
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 20, "total_tokens" => 30}
      })
    end
  end

  defp fake_decisions(conn) do
    expected = %{
      "model" => "typesafe/jev-1.14",
      "state" => "E2E duplicate invoice",
      "questions" => put_in(@decision_questions, ["refund", "type"], "noul")
    }

    if conn.body_params == expected and
         get_req_header(conn, "authorization") == ["Bearer decision-e2e-key"] do
      json(
        conn,
        OpenAIStub.decision_response(
          %{
            "team" => %{
              "type" => "choice",
              "choice" => "billing",
              "probabilities" => %{"billing" => 0.9, "support" => 0.1}
            },
            "refund" => %{"type" => "noul", "noul" => 0.8},
            "urgency" => %{
              "type" => "score",
              "score" => 0.25,
              "probabilities" => %{"0" => 0.75, "1" => 0.25}
            }
          },
          model: "typesafe/jev-1.14"
        )
      )
    else
      conn
      |> put_status(:unprocessable_entity)
      |> json(%{error: "unexpected_decision_fixture_request"})
    end
  end

  defp decision_tool_call(request, messages, system_content) do
    available? =
      Enum.any?(
        Map.get(request, "tools", []),
        &(get_in(&1, ["function", "name"]) == "evaluate_decisions")
      )

    current = messages |> Enum.reverse() |> Enum.take_while(&(&1["role"] != "user"))

    if String.contains?(system_content, "E2E_DECISION_FLOW") and available? and
         not Enum.any?(current, &(&1["role"] == "tool")) do
      %{
        "tool_calls" => [
          %{
            "index" => 0,
            "id" => "e2e-decision-call",
            "type" => "function",
            "function" => %{
              "name" => "evaluate_decisions",
              "arguments" =>
                Jason.encode!(%{state: "E2E duplicate invoice", questions: @decision_questions})
            }
          }
        ]
      }
    end
  end

  defp decision_tool_result(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(&1["role"] != "user"))
    |> Enum.find_value(fn
      %{"role" => "tool", "content" => content} ->
        case Jason.decode(content) do
          {:ok, %{"ok" => true, "result" => %{"decisions" => answers}}} -> Jason.encode!(answers)
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp search_tool_call(request, messages) do
    available? =
      Enum.any?(Map.get(request, "tools", []), fn tool ->
        get_in(tool, ["function", "name"]) == "search_knowledge_base"
      end)

    current_results = messages |> Enum.reverse() |> Enum.take_while(&(&1["role"] != "user"))

    if available? and not Enum.any?(current_results, &(&1["role"] == "tool")) do
      user = messages |> Enum.reverse() |> Enum.find(%{}, &(&1["role"] == "user"))

      query =
        user
        |> Map.get("content", "")
        |> String.split("\n\n[Input context:", parts: 2)
        |> hd()
        |> String.trim()

      %{
        "tool_calls" => [
          %{
            "index" => 0,
            "id" => "e2e-search-#{System.unique_integer([:positive])}",
            "type" => "function",
            "function" => %{
              "name" => "search_knowledge_base",
              "arguments" =>
                Jason.encode!(%{
                  query: query,
                  lexical_terms: search_terms(query),
                  search_mode: "keyword",
                  max_total_results: 3
                })
            }
          }
        ]
      }
    end
  end

  defp search_terms(query) do
    filler = ~w(what do you know about can tell me please the a an is are how of in for)

    query
    |> String.split(~r/[^\p{L}\p{N}_-]+/u, trim: true)
    |> Enum.reject(&(String.downcase(&1) in filler))
    |> Enum.uniq()
  end

  defp llm_delta(content) when is_map(content), do: content
  defp llm_delta(content), do: %{"content" => content}

  defp fake_llm_content(messages, system_content) do
    user_content =
      messages
      |> Enum.reverse()
      |> Enum.find(%{}, &(Map.get(&1, "role") == "user"))
      |> Map.get("content", "")

    cond do
      String.contains?(system_content, "E2E_DECISION_FLOW") ->
        "Decision result:\n```json\n#{decision_tool_result(messages) || "missing decision tool output"}\n```"

      retrieval_call?(system_content) ->
        terms = String.split(user_content, ~r/[^\p{L}\p{N}_-]+/u, trim: true)

        """
        **Query:** #{String.trim(user_content)}
        **Lexical Terms:** #{Jason.encode!(terms)}
        **Language:** eng
        **Positive Answer:** Searching your knowledge base...
        **Negative Answer:** No relevant information found in your knowledge base.
        """

      String.contains?(system_content, "semantic_query") ->
        %{"query" => query, "lexical_terms" => terms, "languages" => languages} =
          Jason.decode!(user_content)

        Jason.encode!(
          Map.new(languages, fn language ->
            {language, %{semantic_query: query, lexical_terms: terms}}
          end)
        )

      true ->
        sources = tool_result_sources(messages) ++ extract_llm_sources(system_content)
        source = List.first(sources)
        tuned? = String.contains?(system_content, "E2E_PROMPT_VARIANT_B")

        body =
          if tuned?,
            do: "Tuned response generated from the updated prompt template.",
            else: "Baseline response generated from the default prompt template."

        if is_binary(source),
          do: "#{body} [[source:#{source}]]",
          else: "#{body} [[memory:llm-general-knowledge]]"
    end
  end

  defp tool_result_sources(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(&1["role"] != "user"))
    |> Enum.filter(&(&1["role"] == "tool"))
    |> Enum.flat_map(&search_result_sources/1)
  end

  defp search_result_sources(message) do
    case Jason.decode(message["content"] || "") do
      {:ok, %{"ok" => true, "result" => %{"chunks" => chunks}}} ->
        for %{"source" => source} <- chunks, is_binary(source), do: source

      _ ->
        []
    end
  end

  defp fake_llm_stream(conn, content) do
    id = "e2e-#{System.unique_integer([:positive])}"

    chunks = [
      Jason.encode!(%{
        "id" => id,
        "object" => "chat.completion.chunk",
        "model" => "e2e-fake",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{"role" => "assistant", "content" => ""},
            "finish_reason" => nil
          }
        ]
      }),
      Jason.encode!(%{
        "id" => id,
        "object" => "chat.completion.chunk",
        "model" => "e2e-fake",
        "choices" => [%{"index" => 0, "delta" => llm_delta(content), "finish_reason" => nil}]
      }),
      Jason.encode!(%{
        "id" => id,
        "object" => "chat.completion.chunk",
        "model" => "e2e-fake",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{},
            "finish_reason" => if(is_map(content), do: "tool_calls", else: "stop")
          }
        ]
      })
    ]

    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)

    Enum.reduce(chunks, conn, fn chunk_json, conn ->
      {:ok, conn} = chunk(conn, "data: #{chunk_json}\n\n")
      conn
    end)
    |> then(fn conn ->
      {:ok, conn} = chunk(conn, "data: [DONE]\n\n")
      conn
    end)
  end

  defp retrieval_call?(system_content),
    do: String.contains?(system_content, "**Positive Answer:**")

  defp extract_llm_sources(system_content) do
    ~r/"source"\s*:\s*"([^"]+)"/
    |> Regex.scan(system_content, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end
end
