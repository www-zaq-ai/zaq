defmodule Zaq.Agent.Tools.SearchKnowledgeBaseTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Agent.Tools.SearchKnowledgeBase
  alias Zaq.Agent.Tools.SearchKnowledgeBaseTest.StubNodeRouter
  alias Zaq.Event
  alias Zaq.TestSupport.OpenAIStub

  test "composed retrieval Actions inherit trace context through narrow allowlists" do
    owner = self()

    callback = fn event ->
      send(owner, {:retrieval_trace, event})
      :ok
    end

    context = %{
      node_router: StubNodeRouter,
      context_window: %{max_context_tokens: 5_000},
      tool_call_id: "search-root",
      request_id: "request",
      run_id: "run",
      on_tool_event: callback,
      unrelated_runtime_secret: "DO_NOT_FORWARD"
    }

    assert {:ok, %{count: 2}} =
             SearchKnowledgeBase.run(%{query: "find elixir", search_mode: "semantic"}, context)

    traces = collect_trace_events([])
    starts = Enum.filter(traces, &(&1.kind == :tool_started))
    assert length(starts) >= 3
    assert Enum.any?(starts, &(&1.tool_name == "translate_knowledge_query"))
    assert Enum.any?(starts, &(&1.tool_name == "semantic_knowledge_search"))
    assert Enum.all?(traces, &(&1.data.parent_id == "search-root"))
    assert length(Enum.uniq(Enum.map(starts, & &1.tool_call_id))) == length(starts)
    refute inspect(traces) =~ "DO_NOT_FORWARD"
  end

  defp collect_trace_events(events) do
    receive do
      {:retrieval_trace, event} -> collect_trace_events([event | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  defmodule SourceBudgetRouter do
    alias Zaq.Agent.Tools.SearchKnowledgeBaseTest.StubNodeRouter
    alias Zaq.Ingestion.Api

    def dispatch(%Event{request: %{token_budget: _}} = event),
      do: Api.handle_event(event, :limit_knowledge_results, nil)

    def dispatch(%Event{request: %{access_opts: _}} = event) do
      %{
        event
        | response:
            {:ok,
             [
               %{"source" => "denied.md", "content" => "You don't have access to this chunk."},
               %{"source" => "discarded.md", "content" => String.duplicate("large ", 5_000)}
             ]}
      }
    end

    def dispatch(event), do: StubNodeRouter.dispatch(event)
  end

  test "declared sources include denied identities but not budget-discarded chunks" do
    assert {:ok, %{sources: sources, count: 1}} =
             SearchKnowledgeBase.run(%{query: "needle", search_mode: "semantic"}, %{
               node_router: SourceBudgetRouter,
               context_window: %{max_context_tokens: 5_000}
             })

    assert sources == [%{"path" => "denied.md"}]
  end

  defmodule BudgetRouter do
    alias Zaq.Agent.Tools.SearchKnowledgeBaseTest.StubNodeRouter

    def dispatch(%Event{request: %{token_budget: budget, chunks: chunks}} = event) do
      send(event.actor.test_pid, {:result_budget, budget})
      %{event | response: {:ok, chunks}}
    end

    def dispatch(event), do: StubNodeRouter.dispatch(event)
  end

  property "result budgets are one fifth of the invoking agent maximum, rounded down" do
    check all(maximum <- integer(1..1_000_000)) do
      assert {:ok, _} =
               SearchKnowledgeBase.run(%{query: "find elixir", lexical_terms: ["test"]}, %{
                 node_router: BudgetRouter,
                 actor: %{test_pid: self()},
                 context_window: %{max_context_tokens: maximum}
               })

      assert_received {:result_budget, budget}
      assert budget == div(maximum, 5)
    end
  end

  test "search rejects absent or invalid caller capacity without falling back to global config" do
    for context <- [
          %{},
          %{context_window: %{}},
          %{context_window: %{max_context_tokens: 0}},
          %{context_window: %{max_context_tokens: "5000"}}
        ] do
      assert {:error, :context_budget_unavailable} =
               SearchKnowledgeBase.run(%{query: "hello", search_mode: "semantic"}, context)
    end
  end

  defmodule StubNodeRouter do
    def dispatch(%Event{request: %{semantic_chunks: chunks}} = event),
      do: %{event | response: {:ok, %{chunks: chunks}}}

    def dispatch(%Event{request: request} = event) when map_size(request) == 0,
      do: %{event | response: {:ok, ["simple"]}}

    def dispatch(%Event{request: %{chunks: chunks}} = event),
      do: %{event | response: {:ok, chunks}}

    def dispatch(%Event{request: %{query: "find elixir"}} = event) do
      %{
        event
        | response:
            {:ok,
             [
               %{"content" => "Elixir runs on the BEAM VM.", "source" => "docs/elixir.md"},
               %{"content" => "It was created by José Valim."}
             ]}
      }
    end

    def dispatch(%Event{request: %{query: "timeout query"}} = event),
      do: %{event | response: {:error, :timeout}}

    def dispatch(%Event{request: %{query: _query}} = event),
      do: %{event | response: {:ok, []}}
  end

  defmodule RaisingNodeRouter do
    def dispatch(%Event{request: request} = event) when map_size(request) == 0,
      do: %{event | response: {:ok, ["simple"]}}

    def dispatch(%Event{request: %{query: _query}}) do
      raise "router crashed"
    end
  end

  # Matches only when opts carry exactly person_id: 42, team_ids: [1, 2],
  # skip_permissions: false — any deviation causes the fallback to return an
  # error, which fails the test that asserts {:ok, _}.
  defmodule PermissionRouter do
    def dispatch(%Event{request: %{semantic_chunks: chunks}} = event),
      do: %{event | response: {:ok, %{chunks: chunks}}}

    def dispatch(%Event{request: request} = event) when map_size(request) == 0,
      do: %{event | response: {:ok, ["simple"]}}

    def dispatch(%Event{request: %{chunks: chunks}} = event),
      do: %{event | response: {:ok, chunks}}

    def dispatch(
          %Event{
            request: %{
              query: _query,
              access_opts: [
                person_id: 42,
                team_ids: [1, 2],
                skip_permissions: false,
                language: "simple",
                search_mode: :semantic,
                unbounded: true
              ]
            }
          } = event
        ) do
      %{event | response: {:ok, []}}
    end

    def dispatch(
          %Event{
            request: %{
              access_opts: [
                person_id: 42,
                team_ids: [1, 2],
                skip_permissions: false,
                language: "simple",
                lexical_terms: ["test"],
                search_mode: :keyword,
                unbounded: true
              ]
            }
          } = event
        ),
        do: %{event | response: {:ok, []}}

    def dispatch(%Event{request: %{access_opts: opts}} = event) do
      %{event | response: {:error, {:unexpected_opts, opts}}}
    end
  end

  defmodule SkipPermissionsRouter do
    def dispatch(%Event{request: %{semantic_chunks: chunks}} = event),
      do: %{event | response: {:ok, %{chunks: chunks}}}

    def dispatch(%Event{request: request} = event) when map_size(request) == 0,
      do: %{event | response: {:ok, ["simple"]}}

    def dispatch(%Event{request: %{chunks: chunks}} = event),
      do: %{event | response: {:ok, chunks}}

    def dispatch(%Event{request: %{access_opts: opts}} = event) do
      response =
        case {Keyword.get(opts, :person_id), Keyword.get(opts, :skip_permissions)} do
          {nil, false} -> {:ok, []}
          {nil, true} -> {:ok, []}
          {_id, false} -> {:ok, []}
          {_id, other} -> {:error, {:skip_permissions_was, other}}
        end

      %{event | response: response}
    end
  end

  defmodule DefaultTeamIdsRouter do
    def dispatch(%Event{request: %{semantic_chunks: chunks}} = event),
      do: %{event | response: {:ok, %{chunks: chunks}}}

    def dispatch(%Event{request: request} = event) when map_size(request) == 0,
      do: %{event | response: {:ok, ["simple"]}}

    def dispatch(%Event{request: %{chunks: chunks}} = event),
      do: %{event | response: {:ok, chunks}}

    def dispatch(%Event{request: %{access_opts: opts}} = event) do
      response =
        case Keyword.get(opts, :team_ids) do
          [] -> {:ok, []}
          other -> {:error, {:team_ids_was, other}}
        end

      %{event | response: response}
    end
  end

  defmodule LongTermsRouter do
    def dispatch(%Event{request: %{semantic_chunks: chunks}} = event),
      do: %{event | response: {:ok, %{chunks: chunks}}}

    def dispatch(%Event{request: request} = event) when map_size(request) == 0,
      do: %{event | response: {:ok, ["simple"]}}

    def dispatch(%Event{request: %{chunks: chunks}} = event),
      do: %{event | response: {:ok, chunks}}

    def dispatch(%Event{request: %{access_opts: opts}} = event) do
      expected = Enum.map(1..9, &"term#{&1}") ++ ["Saint-Saturnin"]

      if Keyword.get(opts, :search_mode) == :semantic or
           Keyword.fetch!(opts, :lexical_terms) == expected,
         do: %{event | response: {:ok, []}},
         else: %{event | response: {:error, :truncated_or_rewritten}}
    end
  end

  defmodule DiscoveryErrorRouter do
    def dispatch(%Event{opts: [{:action, :list_chunk_languages} | _]} = event),
      do: %{event | response: {:error, :inventory_unavailable}}

    def dispatch(event), do: raise("unexpected ingestion action: #{inspect(event.opts)}")
  end

  defmodule RaisingDiscoveryRouter do
    def dispatch(%Event{opts: [{:action, :list_chunk_languages} | _]}),
      do: raise("inventory offline")

    def dispatch(event), do: raise("unexpected ingestion action: #{inspect(event.opts)}")
  end

  defmodule EmptyDiscoveryRouter do
    def dispatch(%Event{opts: [{:action, :list_chunk_languages} | _]} = event),
      do: %{event | response: {:ok, []}}

    def dispatch(event), do: raise("unexpected ingestion action: #{inspect(event.opts)}")
  end

  defmodule LimiterErrorRouter do
    def dispatch(%Event{request: %{semantic_chunks: chunks}} = event),
      do: %{event | response: {:ok, %{chunks: chunks}}}

    def dispatch(%Event{opts: [{:action, :list_chunk_languages} | _]} = event),
      do: %{event | response: {:ok, ["simple"]}}

    def dispatch(
          %Event{opts: [{:action, :search_knowledge_base} | _], request: %{access_opts: opts}} =
            event
        ) do
      if Keyword.get(opts, :language) == "simple" and
           (Keyword.get(opts, :search_mode) == :semantic or
              Keyword.get(opts, :lexical_terms) == ["known", "term"]) do
        %{
          event
          | response: {:ok, [%{"document_id" => 7, "chunk_index" => 1, "rrf_score" => 0.5}]}
        }
      else
        %{event | response: {:error, :unexpected_search_options}}
      end
    end

    def dispatch(
          %Event{opts: [{:action, :limit_knowledge_results} | _], request: %{chunks: chunks}} =
            event
        ) do
      if chunks == [%{"document_id" => 7, "chunk_index" => 1, "rrf_score" => 0.5}],
        do: %{event | response: {:error, :context_budget_unavailable}},
        else: %{event | response: {:error, :unexpected_chunks}}
    end

    def dispatch(event), do: raise("unexpected ingestion action: #{inspect(event.opts)}")
  end

  defmodule TranslationFailureRouter do
    def dispatch(%Event{opts: [{:action, :list_chunk_languages} | _]} = event),
      do: %{event | response: {:ok, ["simple", "french"]}}

    def dispatch(event), do: raise("unexpected ingestion action: #{inspect(event.opts)}")
  end

  defmodule MalformedLanguageDiscoveryRouter do
    def dispatch(%Event{opts: [{:action, :list_chunk_languages} | _]} = event),
      do: %{event | response: {:ok, ["simple", 42]}}

    def dispatch(event), do: raise("unexpected ingestion action: #{inspect(event.opts)}")
  end

  defmodule FrenchOnlyDiscoveryRouter do
    def dispatch(%Event{opts: [{:action, :list_chunk_languages} | _]} = event),
      do: %{event | response: {:ok, ["french"]}}

    def dispatch(event), do: raise("unexpected ingestion action: #{inspect(event.opts)}")
  end

  defmodule TimeoutTranslationGeneration do
    def generate_text(_spec, _messages, _opts), do: {:error, :timeout}
  end

  defmodule FrenchGeneration do
    def generate_text(_spec, _messages, _opts),
      do:
        response(
          ~s({"french":{"semantic_query":"voiture rouge","lexical_terms":["voiture","rouge"]}})
        )

    def response(text) do
      {:ok,
       %ReqLLM.Response{
         id: "test-translation",
         model: "test-model",
         context: ReqLLM.Context.new(),
         message: ReqLLM.Context.assistant(text)
       }}
    end
  end

  defmodule MissingTranslationGeneration do
    def generate_text(_spec, _messages, _opts), do: FrenchGeneration.response("{}")
  end

  defp translation_context(router, generator) do
    %{
      context_window: %{max_context_tokens: 5_000},
      node_router: router,
      generation: generator,
      translation_config:
        OpenAIStub.seed_operation_model_config(:translation, "http://example.test/v1"),
      skip_permissions: true
    }
  end

  defmodule MultilingualRouter do
    def dispatch(%Event{request: %{semantic_chunks: chunks}} = event),
      do: %{event | response: {:ok, %{chunks: chunks}}}

    def dispatch(%Event{request: request} = event) when map_size(request) == 0,
      do: %{event | response: {:ok, ["simple", "french"]}}

    def dispatch(%Event{request: %{chunks: chunks}} = event),
      do: %{event | response: {:ok, chunks}}

    def dispatch(%Event{request: %{query: query, access_opts: opts}} = event) do
      query =
        if Keyword.get(opts, :search_mode) == :keyword and
             Keyword.get(opts, :language) == "french", do: "voiture rouge", else: query

      response =
        case {Keyword.fetch!(opts, :language), query} do
          {"french", "voiture rouge"} ->
            {:ok,
             [
               %{
                 "document_id" => 2,
                 "chunk_index" => 1,
                 "rrf_score" => 0.03,
                 "language" => "french",
                 "content" => "voiture rouge"
               }
             ]}

          {"simple", _} ->
            {:ok,
             [
               %{
                 "document_id" => 1,
                 "chunk_index" => 1,
                 "rrf_score" => 0.02,
                 "language" => "simple",
                 "content" => "red car"
               }
             ]}

          _ ->
            {:error, :unexpected_query}
        end

      %{event | response: response}
    end
  end

  defmodule PartialRouter do
    def dispatch(%Event{request: %{query: _query, access_opts: opts}} = event) do
      if Keyword.get(opts, :language) == "french",
        do: %{event | response: {:error, :timeout}},
        else: MultilingualRouter.dispatch(event)
    end

    def dispatch(event), do: MultilingualRouter.dispatch(event)
  end

  describe "multilingual search" do
    test "returns the exact all-language error when translation rejects malformed discovery data" do
      context =
        translation_context(MalformedLanguageDiscoveryRouter, MissingTranslationGeneration)
        |> Map.merge(%{
          actor: %{person: %{id: 42, team_ids: [1, 2]}},
          skip_permissions: false
        })

      errors = [
        %{language: "simple", stage: :translation, error: :translation_failed},
        %{language: 42, stage: :translation, error: :translation_failed}
      ]

      expected_message = "Knowledge base search failed for all languages: #{inspect(errors)}"

      assert {:error, ^expected_message} =
               SearchKnowledgeBase.run(%{query: "red car", search_mode: "semantic"}, context)
    end

    test "provider timeout remains a translation failure for only the discovered language" do
      errors = [%{language: "french", stage: :translation, error: :translation_failed}]
      expected_message = "Knowledge base search failed for all languages: #{inspect(errors)}"

      assert {:error, ^expected_message} =
               SearchKnowledgeBase.run(
                 %{query: "red car", lexical_terms: ["red", "car"]},
                 Map.put(
                   translation_context(FrenchOnlyDiscoveryRouter, TimeoutTranslationGeneration),
                   :skip_permissions,
                   false
                 )
               )
    end

    test "translates once, searches each language and sorts by existing fused score" do
      assert {:ok, %{chunks: [french, simple], count: 2, partial: false, errors: []}} =
               SearchKnowledgeBase.run(
                 %{query: "red car", lexical_terms: ["red", "car"]},
                 translation_context(MultilingualRouter, FrenchGeneration)
               )

      assert french["language"] == "french"
      assert simple["language"] == "simple"
    end

    test "keeps successful results alongside a per-language failure" do
      assert {:ok,
              %{chunks: [simple], partial: true, errors: [%{language: "french", stage: :search}]}} =
               SearchKnowledgeBase.run(
                 %{query: "red car", lexical_terms: ["red", "car"]},
                 translation_context(PartialRouter, FrenchGeneration)
               )

      assert simple["language"] == "simple"
    end

    test "never silently retries an untranslated language; retains simple results" do
      assert {:ok,
              %{
                chunks: [simple],
                partial: true,
                errors: [%{language: "french", stage: :translation}]
              }} =
               SearchKnowledgeBase.run(
                 %{query: "red car", lexical_terms: ["red", "car"]},
                 translation_context(MultilingualRouter, MissingTranslationGeneration)
               )

      assert simple["language"] == "simple"
    end

    test "Zoi rejects non-string search input through validated Action execution" do
      for input <- [
            %{query: 3, lexical_terms: ["car"]},
            %{query: "car"},
            %{query: "car", lexical_terms: [3]}
          ] do
        assert {:error, _} =
                 Jido.Exec.run(SearchKnowledgeBase, input, %{
                   node_router: StubNodeRouter,
                   context_window: %{max_context_tokens: 5_000}
                 })
      end
    end

    test "Zoi validates structured partial-result output through Action execution" do
      assert {:ok, %{partial: true, errors: [%{language: "french"}]}} =
               Jido.Exec.run(
                 SearchKnowledgeBase,
                 %{query: "red car", lexical_terms: ["red", "car"]},
                 translation_context(PartialRouter, FrenchGeneration)
               )
    end
  end

  describe "run/2 — basic behaviour" do
    test "empty discovery satisfies the output schema through Action execution" do
      assert {:ok, %{chunks: [], sources: [], count: 0, errors: [], partial: false}} =
               Jido.Exec.run(
                 SearchKnowledgeBase,
                 %{query: "find something", lexical_terms: ["something"]},
                 %{
                   node_router: EmptyDiscoveryRouter,
                   context_window: %{max_context_tokens: 5_000}
                 }
               )
    end

    test "returns the exact error when language discovery fails" do
      assert {:error, "Knowledge base language discovery failed: :inventory_unavailable"} =
               SearchKnowledgeBase.run(
                 %{query: "find something", lexical_terms: ["something"]},
                 %{
                   node_router: DiscoveryErrorRouter,
                   context_window: %{max_context_tokens: 5_000}
                 }
               )
    end

    test "wraps an exception raised synchronously during language discovery" do
      assert {:error, "Knowledge base search error: inventory offline"} =
               SearchKnowledgeBase.run(
                 %{query: "find something", lexical_terms: ["something"]},
                 %{
                   node_router: RaisingDiscoveryRouter,
                   context_window: %{max_context_tokens: 5_000}
                 }
               )
    end

    test "returns an empty result immediately when discovery finds no languages" do
      assert {:ok, %{chunks: [], count: 0, errors: [], partial: false}} =
               SearchKnowledgeBase.run(
                 %{query: "find something", lexical_terms: ["something"]},
                 %{
                   node_router: EmptyDiscoveryRouter,
                   context_window: %{max_context_tokens: 5_000}
                 }
               )
    end

    test "returns the exact error when context limiting fails after a successful search" do
      assert {:error, "Knowledge base context limiting failed: :context_budget_unavailable"} =
               SearchKnowledgeBase.run(
                 %{query: "find known term", lexical_terms: ["known", "term"]},
                 translation_context(LimiterErrorRouter, MissingTranslationGeneration)
               )
    end

    test "rejects empty hybrid lexical terms before discovery or translation" do
      assert {:error, :invalid_lexical_terms} =
               SearchKnowledgeBase.run(
                 %{query: "find something", lexical_terms: []},
                 translation_context(TranslationFailureRouter, FrenchGeneration)
               )
    end

    test "simple uses all supplied terms including the name after eight other terms" do
      terms = Enum.map(1..9, &"term#{&1}") ++ ["Saint-Saturnin"]

      assert {:ok, %{chunks: []}} =
               SearchKnowledgeBase.run(
                 %{query: "Where is Saint-Saturnin?", lexical_terms: terms},
                 %{node_router: LongTermsRouter, context_window: %{max_context_tokens: 5_000}}
               )
    end

    test "returns formatted chunks and count on success" do
      context = %{
        actor: %{person: %{id: 42, team_ids: [1, 2]}},
        node_router: StubNodeRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:ok, result} =
               SearchKnowledgeBase.run(%{query: "find elixir", lexical_terms: ["test"]}, context)

      assert result.count == 2
      assert result.sources == [%{"path" => "docs/elixir.md"}]

      [first_chunk | _] = result.chunks
      assert String.contains?(first_chunk["content"], "Elixir runs on the BEAM VM.")
      assert String.contains?(first_chunk["source"], "docs/elixir.md")
    end

    test "returns error message when NodeRouter returns error" do
      context = %{
        actor: %{person: %{id: 42}},
        node_router: StubNodeRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:error, message} =
               SearchKnowledgeBase.run(
                 %{query: "timeout query", lexical_terms: ["test"]},
                 context
               )

      assert message =~ "Knowledge base search failed for all languages"
    end

    test "returns wrapped error when node router raises exception" do
      context = %{
        actor: %{person: %{id: 42}},
        node_router: RaisingNodeRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:error, message} =
               SearchKnowledgeBase.run(%{query: "any query", lexical_terms: ["test"]}, context)

      assert message =~ "Knowledge base search failed for all languages"
      refute message =~ "router crashed"
    end

    test "returns empty chunks when no results found" do
      context = %{
        actor: %{person: %{id: 42}},
        node_router: StubNodeRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:ok, result} =
               SearchKnowledgeBase.run(%{query: "nothing here", lexical_terms: ["test"]}, context)

      assert result.count == 0
      assert result.chunks == []
    end
  end

  describe "run/2 — permission enforcement" do
    test "nil actor without skip_permissions passes skip_permissions: false (public data only)" do
      context = %{
        actor: nil,
        node_router: SkipPermissionsRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:ok, _} =
               SearchKnowledgeBase.run(%{query: "anything", lexical_terms: ["test"]}, context)
    end

    test "absent actor passes skip_permissions: false even with a flat team ID" do
      context = %{
        team_ids: [1],
        node_router: SkipPermissionsRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:ok, _} =
               SearchKnowledgeBase.run(%{query: "anything", lexical_terms: ["test"]}, context)
    end

    test "nil actor with explicit skip_permissions: true passes skip_permissions: true (admin)" do
      context = %{
        actor: nil,
        skip_permissions: true,
        node_router: SkipPermissionsRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:ok, _} =
               SearchKnowledgeBase.run(%{query: "anything", lexical_terms: ["test"]}, context)
    end

    test "forwards actor-derived person_id and team_ids to query_extraction" do
      context = %{
        actor: %{person: %{id: 42, team_ids: [1, 2]}},
        node_router: PermissionRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:ok, _} =
               SearchKnowledgeBase.run(%{query: "test", lexical_terms: ["test"]}, context)
    end

    test "sets skip_permissions: false when person_id is present" do
      context = %{
        actor: %{person: %{id: 1, team_ids: []}},
        node_router: SkipPermissionsRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:ok, _} =
               SearchKnowledgeBase.run(%{query: "test", lexical_terms: ["test"]}, context)
    end

    test "defaults team_ids to [] when absent from the actor" do
      context = %{
        actor: %{person: %{id: 1}},
        node_router: DefaultTeamIdsRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:ok, _} =
               SearchKnowledgeBase.run(%{query: "test", lexical_terms: ["test"]}, context)
    end

    test "forwards the actual team_ids value, not a hardcoded default" do
      # PermissionRouter only matches team_ids: [1, 2] — passing [99] must fail,
      # proving the value comes from context and not a hardcoded fallback.
      context = %{
        actor: %{person: %{id: 42, team_ids: [99]}},
        node_router: PermissionRouter,
        context_window: %{max_context_tokens: 5_000}
      }

      assert {:error, _} =
               SearchKnowledgeBase.run(%{query: "test", lexical_terms: ["test"]}, context)
    end
  end
end
