defmodule Zaq.Agent.Tools.Workflow.ConditionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Jido.AI.ToolAdapter
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.Workflow.Condition
  alias Zaq.Engine.Workflows.Action

  @ctx %{}

  describe "validated Action contract" do
    test "advertises maps and strings without making optional fields Batch inputs" do
      schema = ToolAdapter.from_action(Condition).parameter_schema

      assert schema.required == [:input]
      assert %{anyOf: [%{type: :object}, %{type: :string}]} = schema.properties.input
      assert %{type: :array, items: %{type: :object}} = schema.properties.conditions
      assert {:ok, {:input, :item}} = Action.batch_field(Condition)
    end

    test "uses the root fallback and defaults when authored fields are omitted" do
      assert {:ok, %{passed: true, input: %{"status" => "open"}}} =
               ActionContract.execute(Condition, %{"status" => "open"}, @ctx)
    end

    test "passes through resolved maps, resolved strings and unmatched literal strings" do
      fact = %{"active" => true}
      context = %{__cascade__: %{"start" => %{"record" => fact, "label" => "ready"}}}

      for {input, expected} <- [
            {"start.record", fact},
            {"start.label", "ready"},
            {"literal", "literal"}
          ] do
        assert {:ok, %{passed: true, input: ^expected}} =
                 ActionContract.execute(Condition, %{"input" => input}, context)
      end
    end

    test "keeps routing output free of input for passing and failing JSONB rules" do
      for {active, expected} <- [{true, true}, {false, false}] do
        rules = [%{"key" => "active", "value" => true}]

        assert {:ok, %{passed: ^expected} = result} =
                 ActionContract.execute(
                   Condition,
                   %{
                     "input" => %{"active" => active},
                     "conditions" => rules,
                     "on_fail" => "continue"
                   },
                   @ctx
                 )

        refute Map.has_key?(result, :input)
        assert Map.get(result, :failed_conditions, []) == if(active, do: [], else: rules)
      end
    end

    test "contains returns a boolean for matching, absent and non-list facts" do
      comparison = %{"key" => "attachment_mime_types", "op" => "contains", "value" => "image/png"}

      for {input, passed} <- [
            {%{"attachment_mime_types" => ["audio/mpeg", "image/png"]}, true},
            {%{"attachment_mime_types" => "image/png"}, false},
            {%{"attachment_mime_types" => []}, false},
            {%{}, false}
          ] do
        assert {:ok, %{passed: ^passed}} =
                 ActionContract.execute(
                   Condition,
                   %{"input" => input, "conditions" => [comparison], "on_fail" => "continue"},
                   @ctx
                 )
      end
    end

    property "rejects unsupported resolved inputs before applying condition defaults" do
      invalid = one_of([integer(), float(), boolean(), constant(nil), list_of(integer())])

      check all(value <- invalid, mode <- member_of([:halt, :continue])) do
        params = %{
          input: "start.value",
          on_fail: mode,
          conditions: [%{"key" => "x", "value" => 1, "default" => 1}]
        }

        context = %{__cascade__: %{"start" => %{"value" => value}}}

        assert {:error, "Condition input must resolve to a map or string"} =
                 Condition.run(params, context)
      end
    end
  end

  describe "run/2 — all conditions pass" do
    test "atom-keyed input" do
      input = %{active: true, flagged: false, name: "John", age: 20, gender: "male"}

      conditions = [
        %{"key" => "active", "value" => true},
        %{"key" => "flagged", "value" => false}
      ]

      assert {:ok, %{passed: true, input: ^input}} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "string-keyed input" do
      input = %{"active" => true, "flagged" => false}

      conditions = [
        %{"key" => "active", "value" => true},
        %{"key" => "flagged", "value" => false}
      ]

      assert {:ok, %{passed: true, input: ^input}} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "empty conditions list always passes" do
      input = %{active: false}

      assert {:ok, %{passed: true}} =
               Condition.run(%{input: input, conditions: []}, @ctx)
    end
  end

  describe "run/2 — conditions fail with on_fail: :halt (default)" do
    test "returns error string listing failed condition keys" do
      input = %{active: false, flagged: true}

      conditions = [
        %{"key" => "active", "value" => true},
        %{"key" => "flagged", "value" => false}
      ]

      assert {:error, reason} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)

      assert String.starts_with?(reason, "Condition not met:")
      assert reason =~ "active must equal true but was false"
      assert reason =~ "flagged must equal false but was true"
    end

    test "partial failure — only failing key is in the error string" do
      input = %{active: true, flagged: true}

      conditions = [
        %{"key" => "active", "value" => true},
        %{"key" => "flagged", "value" => false}
      ]

      assert {:error, reason} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)

      assert reason == "Condition not met: flagged must equal false but was true"
    end
  end

  describe "run/2 — clear error names every failed field (position example)" do
    test "two failing position conditions produce a self-explanatory message" do
      person = %{"name" => "John Doe", "age" => 24, "position" => "CTO"}

      conditions = [
        %{"key" => "position", "op" => "eq", "value" => "CFO"},
        %{"key" => "position", "op" => "eq", "value" => "CEO"}
      ]

      assert {:error, reason} = Condition.run(%{input: person, conditions: conditions}, @ctx)

      assert reason ==
               ~s(Condition not met: position must equal "CFO" but was "CTO"; ) <>
                 ~s(position must equal "CEO" but was "CTO")
    end
  end

  describe "run/2 — comparison operators via EdgeCondition" do
    test "lt passes when actual is less than value" do
      input = %{"email_state" => 3}
      conditions = [%{"key" => "email_state", "op" => "lt", "value" => 4}]

      assert {:ok, %{passed: true}} = Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "lt fails when actual equals value" do
      input = %{"email_state" => 4}
      conditions = [%{"key" => "email_state", "op" => "lt", "value" => 4}]

      assert {:error, "Condition not met: email_state must be less than 4 but was 4"} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "gt passes when actual is greater than value" do
      input = %{"score" => 10}
      conditions = [%{"key" => "score", "op" => "gt", "value" => 5}]

      assert {:ok, %{passed: true}} = Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "neq passes when actual differs from value" do
      input = %{"status" => "active"}
      conditions = [%{"key" => "status", "op" => "neq", "value" => "inactive"}]

      assert {:ok, %{passed: true}} = Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "in passes when actual is a member of value list" do
      input = %{"role" => "admin"}
      conditions = [%{"key" => "role", "op" => "in", "value" => ["admin", "owner"]}]

      assert {:ok, %{passed: true}} = Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "not_empty passes for non-blank value" do
      input = %{"name" => "Alice"}
      conditions = [%{"key" => "name", "op" => "not_empty"}]

      assert {:ok, %{passed: true}} = Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "empty passes for nil value" do
      input = %{"name" => nil}
      conditions = [%{"key" => "name", "op" => "empty"}]

      assert {:ok, %{passed: true}} = Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "presence compares missing and observed values without treating false as empty" do
      for {input, default, empty?} <- [
            {%{}, nil, true},
            {%{"flag" => nil}, false, true},
            {%{"flag" => false}, nil, false},
            {%{"flag" => true}, nil, false},
            {%{}, false, false}
          ],
          {op, expected} <- [{"empty", empty?}, {"not_empty", not empty?}] do
        comparison = %{"key" => "flag", "op" => op, "default" => default}
        params = %{input: input, conditions: [comparison], on_fail: :continue}
        assert {:ok, %{passed: ^expected}} = Condition.run(params, @ctx)
      end
    end

    test "defaults to eq when op is omitted" do
      input = %{"active" => true}
      conditions = [%{"key" => "active", "value" => true}]

      assert {:ok, %{passed: true}} = Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "not_empty failure produces special message without actual value" do
      input = %{"name" => ""}
      conditions = [%{"key" => "name", "op" => "not_empty"}]

      assert {:error, "Condition not met: name must not be empty"} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "empty failure includes rendered actual value" do
      input = %{"name" => "Alice"}
      conditions = [%{"key" => "name", "op" => "empty"}]

      assert {:error, ~s(Condition not met: name must be empty but was "Alice")} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "neq failure renders must not equal" do
      input = %{"status" => "active"}
      conditions = [%{"key" => "status", "op" => "neq", "value" => "active"}]

      assert {:error, ~s(Condition not met: status must not equal "active" but was "active")} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "gt failure renders must be greater than" do
      input = %{"score" => 5}
      conditions = [%{"key" => "score", "op" => "gt", "value" => 10}]

      assert {:error, "Condition not met: score must be greater than 10 but was 5"} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "gte failure renders must be at least" do
      input = %{"score" => 4}
      conditions = [%{"key" => "score", "op" => "gte", "value" => 5}]

      assert {:error, "Condition not met: score must be at least 5 but was 4"} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "lte failure renders must be at most" do
      input = %{"score" => 6}
      conditions = [%{"key" => "score", "op" => "lte", "value" => 5}]

      assert {:error, "Condition not met: score must be at most 5 but was 6"} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "in failure renders must be one of" do
      input = %{"role" => "viewer"}
      conditions = [%{"key" => "role", "op" => "in", "value" => ["admin", "owner"]}]

      assert {:error,
              ~s(Condition not met: role must be one of ["admin", "owner"] but was "viewer")} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end
  end

  describe "run/2 — default value for missing keys" do
    test "uses default when key is absent and condition passes" do
      input = %{"active" => true}
      conditions = [%{"key" => "email_state", "op" => "lt", "value" => 4, "default" => 0}]

      assert {:ok, %{passed: true}} = Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "uses default when key is absent and condition fails" do
      input = %{"active" => true}
      conditions = [%{"key" => "email_state", "op" => "lt", "value" => 0, "default" => 0}]

      assert {:error, "Condition not met: email_state must be less than 0 but was 0"} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "missing key without default fails the condition" do
      input = %{"active" => true}
      conditions = [%{"key" => "email_state", "op" => "lt", "value" => 4}]

      assert {:error, "Condition not met: email_state must be less than 4 but was empty"} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end
  end

  describe "run/2 — conditions fail with on_fail: :continue" do
    test "returns ok with passed: false and failed_conditions (no input passthrough)" do
      input = %{active: false}

      conditions = [%{"key" => "active", "value" => true}]

      # Routing mode omits `input` so it cannot clobber a downstream node's own param.
      assert {:ok, result} =
               Condition.run(%{input: input, conditions: conditions, on_fail: :continue}, @ctx)

      assert %{passed: false, failed_conditions: [_]} = result
      refute Map.has_key?(result, :input)
    end

    test "passing conditions in continue mode emit only passed: true" do
      input = %{active: true}
      conditions = [%{"key" => "active", "value" => true}]

      assert {:ok, result} =
               Condition.run(%{input: input, conditions: conditions, on_fail: :continue}, @ctx)

      assert result == %{passed: true}
    end
  end

  describe "nested groups" do
    test "an empty outer OR does not match" do
      params = %{input: %{}, conditions: [], match: :any, on_fail: :continue}
      assert {:ok, %{passed: false}} = Condition.run(params, @ctx)

      assert {:error, "Condition not met: no alternatives were configured"} =
               Condition.run(%{params | on_fail: :halt}, @ctx)
    end

    property "recursive definitions match the boolean result of their AND and OR groups" do
      leaf =
        StreamData.map(boolean(), fn expected ->
          {%{"key" => "present", "value" => expected}, expected}
        end)

      rule_tree =
        tree(leaf, fn child ->
          gen all(
                match <- member_of(["all", "any"]),
                entries <- list_of(child, min_length: 1, max_length: 3)
              ) do
            {rules, truth_values} = Enum.unzip(entries)

            expected =
              if match == "all", do: Enum.all?(truth_values), else: Enum.any?(truth_values)

            {%{"match" => match, "conditions" => rules}, expected}
          end
        end)

      check all({rule, expected} <- rule_tree) do
        params = %{input: %{"present" => true}, conditions: [rule], on_fail: :continue}
        assert {:ok, %{passed: ^expected}} = Condition.run(params, @ctx)
      end
    end

    test "evaluates mixed groups from JSONB, including cascade and explicit false" do
      params = %{
        "match" => "any",
        "on_fail" => "continue",
        "conditions" => [
          %{"key" => "dm", "value" => true},
          %{
            "match" => "all",
            "conditions" => [
              %{"key" => "start.enabled", "value" => true},
              %{
                "match" => "any",
                "conditions" => [
                  %{"key" => "explicit_mention", "value" => true},
                  %{"key" => "thread", "value" => false}
                ]
              }
            ]
          }
        ]
      }

      context = %{__cascade__: %{"start" => %{"enabled" => true}}}

      assert {:ok, %{passed: true}} =
               ActionContract.execute(
                 Condition,
                 Map.put(params, "input", %{"thread" => false}),
                 context
               )

      assert {:ok, %{passed: false, failed_conditions: [_dm, _group]} = result} =
               ActionContract.execute(Condition, Map.put(params, "input", %{}), context)

      refute Map.has_key?(result, :input)
    end

    test "preserves explicit nil and only uses a fallback for an unresolved negative comparison" do
      rule = %{key: "flag", op: :neq, value: true}
      params = %{conditions: [rule], on_fail: :continue}

      for input <- [%{}, %{"flag" => nil}] do
        assert {:ok, %{passed: false}} = Condition.run(Map.put(params, :input, input), @ctx)
      end

      assert {:ok, %{passed: true}} =
               Condition.run(%{params | conditions: [Map.put(rule, :default, false)]}, @ctx)

      assert {:ok, %{passed: true}} =
               Condition.run(
                 %{input: %{"flag" => nil}, conditions: [%{key: "flag", value: nil}]},
                 @ctx
               )

      assert {:ok, %{passed: true}} =
               Condition.run(
                 %{input: %{}, conditions: [%{key: "flag", op: :empty}], on_fail: :continue},
                 @ctx
               )
    end

    test "rejects malformed entries even when an earlier alternative passes" do
      valid = %{"key" => "active", "value" => true}

      for invalid <- [
            %{"match" => "any", "conditions" => []},
            %{"match" => "all", "conditions" => nil},
            %{"match" => "none", "conditions" => [valid]},
            %{"conditions" => [valid]},
            %{"match" => "any", "conditions" => [valid], "key" => "active"},
            %{"key" => "active", "op" => "matches", "value" => true},
            %{"key" => "active", "op" => "in", "value" => true},
            %{"key" => "", "value" => true},
            %{"key" => "active"},
            "invalid"
          ] do
        params = %{match: :any, conditions: [valid, invalid], on_fail: :continue}

        assert {:error, "Invalid condition definition at conditions[2]" <> _} =
                 Condition.run(Map.put(params, :input, %{"active" => true}), @ctx)

        assert {:error, _} = Condition.validate(%{"params" => params})
      end
    end
  end

  describe "run/2 — atom key in condition map" do
    test "fetch_value with atom key returns directly from atom-keyed input" do
      input = %{active: true}
      conditions = [%{key: :active, value: true}]

      assert {:ok, %{passed: true}} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "fetch_value with atom key falls back to string-keyed input" do
      input = %{"active" => true}
      conditions = [%{key: :active, value: true}]

      assert {:ok, %{passed: true}} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "fetch_value with atom key falls back to string key in input" do
      # Condition key is an atom (e.g. from an atom-keyed condition map),
      # input is string-keyed — fetch_value/2 atom clause falls back to Atom.to_string(key).
      input = %{"active" => true}
      # Pass atom key via the condition map directly using atom key :key
      conditions = [%{key: "active", value: true}]

      assert {:ok, %{passed: true}} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "fetch_value with atom key finds value directly in atom-keyed input" do
      # Both key and input are atom-keyed — the first Map.fetch hits directly.
      input = %{score: 10}
      conditions = [%{key: "score", value: 10}]

      assert {:ok, %{passed: true}} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "to_op with atom op is a pass-through" do
      # op as an atom (not a string) exercises to_op/1 atom clause (line 127).
      input = %{"active" => true}
      conditions = [%{"key" => "active", "op" => :eq, "value" => true}]

      assert {:ok, %{passed: true}} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end
  end

  describe "run/2 — ArgumentError rescue paths" do
    test "get_field rescues ArgumentError when string_key atom does not exist (line 124)" do
      # Use a key string that has never been interned as an atom in this VM session.
      # String.to_existing_atom/1 will raise ArgumentError, triggering the rescue nil path.
      # The condition key is also used in the failed_conditions list via Map.get fallback.
      unique_key = "never_seen_atom_xyz_#{System.unique_integer([:positive])}"
      input = %{}
      conditions = [%{"key" => unique_key, "value" => true}]

      # The condition will fail (key not found, no default) but must not raise
      assert {:error, "Condition not met: " <> _} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "fetch_value rescues ArgumentError when binary key atom does not exist (line 141)" do
      # Binary key where String.to_existing_atom raises because the atom was never created.
      # fetch_value/2 string-key clause rescues ArgumentError and returns :error,
      # triggering the default-value fallback path.
      unique_key = "fetch_value_rescue_xyz_#{System.unique_integer([:positive])}"
      input = %{}
      conditions = [%{"key" => unique_key, "value" => "anything", "default" => "anything"}]

      # With a default that matches value, the condition passes
      assert {:ok, %{passed: true}} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end
  end

  # ---------------------------------------------------------------------------
  # Blocker 1 (issue #508): a Condition as the FIRST node of a run triggered by
  # a dispatched event has no upstream node to produce an `:input` key. The
  # trigger payload seeds the fact at root, so the condition must evaluate
  # against the incoming fact at root instead of crashing on a missing `:input`.
  # ---------------------------------------------------------------------------
  describe "run/2 — first node off a trigger (root-fact contract)" do
    test "evaluates a root key when the trigger payload seeds the fact (no :input)" do
      params = %{
        "name" => "Jad",
        "age" => 32,
        "position" => "CTO",
        conditions: [%{"key" => "position", "op" => "eq", "value" => "CTO"}]
      }

      assert {:ok, %{passed: true}} = Condition.run(params, @ctx)
    end

    test "resolves a dotted path into a nested map at root" do
      params = %{
        profile: %{"position" => "CTO"},
        conditions: [%{"key" => "profile.position", "op" => "eq", "value" => "CTO"}]
      }

      assert {:ok, %{passed: true}} = Condition.run(params, @ctx)
    end

    test "explicit :input still wins (mid-DAG behaviour preserved)" do
      params = %{
        "position" => "CFO",
        input: %{"position" => "CTO"},
        conditions: [%{"key" => "position", "op" => "eq", "value" => "CTO"}]
      }

      assert {:ok, %{passed: true}} = Condition.run(params, @ctx)
    end

    # Additive guarantee: the root-fallback never weakens mid-DAG behaviour — when
    # `:input` is present it remains authoritative, regardless of any extra keys
    # sitting at the fact root (e.g. a persistent `start` namespace or cascade).
    property "explicit :input is authoritative regardless of arbitrary root noise" do
      check all(
              val <- StreamData.integer(),
              noise <-
                StreamData.map_of(
                  StreamData.string(:alphanumeric, min_length: 3),
                  StreamData.integer(),
                  max_length: 5
                )
            ) do
        base = %{
          input: %{"field" => val},
          conditions: [%{"key" => "field", "op" => "eq", "value" => val}]
        }

        # Plant a conflicting root value; :input must still win.
        noisy = noise |> Map.put("field", val + 1) |> Map.merge(base)

        assert {:ok, %{passed: true}} = Condition.run(base, @ctx)
        assert {:ok, %{passed: true}} = Condition.run(noisy, @ctx)
      end
    end
  end

  describe "run/2 — cascade-aware resolution (FactLookup parity with edges)" do
    test "resolves a node-qualified key from context.__cascade__" do
      ctx = %{__cascade__: %{"store_context" => %{record: %{id: 7}}}}
      conditions = [%{"key" => "store_context.record.id", "op" => "eq", "value" => 7}]

      assert {:ok, %{passed: true}} = Condition.run(%{conditions: conditions}, ctx)
    end

    test "resolves the persistent start.* namespace from the cascade" do
      ctx = %{__cascade__: %{start: %{"company context file" => "drive-123"}}}
      conditions = [%{"key" => "start.company context file", "op" => "not_empty"}]

      assert {:ok, %{passed: true}} = Condition.run(%{conditions: conditions}, ctx)
    end

    test "the original input is returned unchanged (cascade only augments the lookup view)" do
      input = %{"company context file" => ""}
      ctx = %{__cascade__: %{start: input}}
      conditions = [%{"key" => "company context file", "op" => "empty"}]

      assert {:ok, %{passed: true, input: ^input}} =
               Condition.run(%{input: input, conditions: conditions}, ctx)
    end
  end

  describe "run/2 — on_fail normalization (string forms from JSONB)" do
    test "string \"continue\" routes instead of halting" do
      input = %{active: false}
      conditions = [%{"key" => "active", "value" => true}]

      assert {:ok, %{passed: false, failed_conditions: [_]}} =
               Condition.run(%{input: input, conditions: conditions, on_fail: "continue"}, @ctx)
    end

    test "string \"halt\" stops the step" do
      input = %{active: false}
      conditions = [%{"key" => "active", "value" => true}]

      assert {:error, "Condition not met: active must equal true but was false"} =
               Condition.run(%{input: input, conditions: conditions, on_fail: "halt"}, @ctx)
    end

    test "an unrecognized on_fail value defaults to halt" do
      input = %{active: false}
      conditions = [%{"key" => "active", "value" => true}]

      assert {:error, "Condition not met: active must equal true but was false"} =
               Condition.run(%{input: input, conditions: conditions, on_fail: "bogus"}, @ctx)
    end
  end

  describe "run/2 — non-map input" do
    test "a scalar input falls back to condition defaults without raising" do
      params = %{
        input: "scalar-input",
        conditions: [%{"key" => "x", "op" => "eq", "value" => 1, "default" => 1}]
      }

      assert {:ok, %{passed: true, input: "scalar-input"}} = Condition.run(params, @ctx)
    end
  end

  describe "run/2 — date conditions (type: date/datetime)" do
    test "passes when a date field is chronologically before the expected date" do
      input = %{"due_date" => "2026-07-01"}

      conditions = [
        %{"key" => "due_date", "type" => "date", "op" => "lt", "value" => "2026-07-10"}
      ]

      assert {:ok, %{passed: true, input: ^input}} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "fails with a date-phrased message when the date is not before the bound" do
      input = %{"due_date" => "2026-07-10"}

      conditions = [
        %{"key" => "due_date", "type" => "date", "op" => "lt", "value" => "2026-07-01"}
      ]

      assert {:error, reason} = Condition.run(%{input: input, conditions: conditions}, @ctx)

      assert reason ==
               ~s(Condition not met: due_date must be before "2026-07-01" but was "2026-07-10")
    end

    test "date failure messages use chronological comparison phrases" do
      input = %{"due_date" => "2026-07-10"}

      cases = [
        {"eq", "2026-07-11", ~s(must be "2026-07-11")},
        {"neq", "2026-07-10", ~s(must not be "2026-07-10")},
        {"gt", "2026-07-11", ~s(must be after "2026-07-11")},
        {"gte", "2026-07-11", ~s(must be on or after "2026-07-11")},
        {"lte", "2026-07-09", ~s(must be on or before "2026-07-09")}
      ]

      for {op, expected, phrase} <- cases do
        conditions = [
          %{"key" => "due_date", "type" => "date", "op" => op, "value" => expected}
        ]

        assert {:error, reason} = Condition.run(%{input: input, conditions: conditions}, @ctx)
        assert reason == ~s(Condition not met: due_date #{phrase} but was "2026-07-10")
      end
    end

    test "date condition with non-date operator falls back to the operator phrase" do
      input = %{"due_date" => "2026-07-10"}

      conditions = [
        %{
          "key" => "due_date",
          "type" => "date",
          "op" => "in",
          "value" => ["2026-07-08", "2026-07-09"]
        }
      ]

      assert {:error,
              ~s(Condition not met: due_date must be one of ["2026-07-08", "2026-07-09"] but was "2026-07-10")} =
               Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "regression: two dates where term order disagrees with chronology" do
      # ~D[2020-12-31] < ~D[2021-01-01] chronologically, but term order (day-first)
      # sorts it as greater. With type: "date" the node compares chronologically.
      input = %{"created" => ~D[2020-12-31]}

      conditions = [
        %{"key" => "created", "type" => "date", "op" => "lt", "value" => "2021-01-01"}
      ]

      assert {:ok, %{passed: true}} = Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "relative age: last_sent_at older than 7 days (datetime, relative map)" do
      # A fixed far-past instant is unambiguously older than now-7d regardless of the
      # wall clock, so this stays deterministic without injecting a clock.
      input = %{"last_sent_at" => "2000-01-01T00:00:00Z"}

      conditions = [
        %{
          "key" => "last_sent_at",
          "type" => "datetime",
          "op" => "lt",
          "value" => %{"from" => "now", "days" => -7}
        }
      ]

      assert {:ok, %{passed: true}} = Condition.run(%{input: input, conditions: conditions}, @ctx)
    end

    test "routes (continue) on a failing date condition" do
      input = %{"due_date" => "2026-07-10"}

      conditions = [
        %{"key" => "due_date", "type" => "date", "op" => "lt", "value" => "2026-07-01"}
      ]

      assert {:ok, %{passed: false, failed_conditions: [_]}} =
               Condition.run(%{input: input, conditions: conditions, on_fail: :continue}, @ctx)
    end

    test "resolves a node-qualified date key from the cascade" do
      ctx = %{__cascade__: %{"store_context" => %{record: %{created_at: "2026-01-01"}}}}

      conditions = [
        %{
          "key" => "store_context.record.created_at",
          "type" => "date",
          "op" => "lt",
          "value" => "2026-06-01"
        }
      ]

      assert {:ok, %{passed: true}} = Condition.run(%{conditions: conditions}, ctx)
    end
  end

  describe "run/2 — string input as a cascade reference" do
    setup do
      # Relative to now so the fixture never drifts out of the condition's
      # `today - 10 days` window as wall-clock time moves on.
      last_message_date =
        DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.to_iso8601()

      cascade = %{
        "build_history" => %{
          "metadata" => %{"total" => %{"last_message_date" => last_message_date}}
        }
      }

      {:ok, ctx: %{__cascade__: cascade}}
    end

    test "resolves a dotted string input to the referenced map, then reads keys from it",
         %{ctx: ctx} do
      conditions = [
        %{
          "key" => "total.last_message_date",
          "type" => "datetime",
          "op" => "gte",
          "value" => %{"from" => "today", "days" => -10}
        }
      ]

      # last_message_date is within the allowed window → passes. Without reference
      # resolution the string input would make the key miss and pin passed to false.
      assert {:ok, %{passed: true}} =
               Condition.run(
                 %{input: "build_history.metadata", conditions: conditions, on_fail: :continue},
                 ctx
               )
    end

    test "an unresolvable reference falls back to the raw string (keys miss, no crash)",
         %{ctx: ctx} do
      conditions = [%{"key" => "total.last_message_date", "op" => "not_empty"}]

      assert {:ok, %{passed: false, failed_conditions: [_]}} =
               Condition.run(
                 %{input: "does_not.exist", conditions: conditions, on_fail: :continue},
                 ctx
               )
    end

    test "a map input is still used directly (regression)", %{ctx: ctx} do
      conditions = [%{"key" => "flag", "value" => true}]

      assert {:ok, %{passed: true}} =
               Condition.run(%{input: %{"flag" => true}, conditions: conditions}, ctx)
    end
  end

  describe "Action lifecycle hooks (contract defaults)" do
    test "on_success passes the result through and on_failure returns :ok" do
      assert {:ok, %{a: 1}} = Condition.on_success(%{a: 1}, %{})
      assert :ok = Condition.on_failure(:boom, %{})
    end
  end
end
