defmodule Zaq.ResourcePolicies.SourceInheritanceTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.ResourcePolicies.{ResourceRef, SourceInheritance}

  @defaults %{classification_level: 9, clearance_level: 7}

  defp ref(n),
    do:
      {"storage_entry",
       "00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(n), 12, "0")}"}

  defp node(kind, parents, root \\ false),
    do: %{kind: kind, parents: parents, root: root, complete: true}

  defp graph(nodes, target \\ ref(1)), do: %{resource: target, nodes: nodes}

  defp chain do
    graph(%{
      ref(1) => node(:file, [ref(2)]),
      ref(2) => node(:folder, [ref(3)]),
      ref(3) => node(:folder, [], true)
    })
  end

  test "public graph validation returns canonical coordinates without calculating policies" do
    %{resource: resource, nodes: nodes} = valid = chain()
    assert {:ok, ^resource, ^nodes} = SourceInheritance.validate_graph(valid)

    invalid = %{
      valid
      | nodes: Map.update!(nodes, ref(3), &%{&1 | parents: [ref(2)], root: false})
    }

    assert {:error, :invalid_source_graph} = SourceInheritance.validate_graph(invalid)

    assert {:error, :invalid_source_graph} =
             SourceInheritance.resolve(
               invalid,
               %{ref(1) => %{classification_level: 0, clearance_level: 0}},
               @defaults
             )

    oversized = %{valid | nodes: Map.new(1..1001, fn n -> {ref(n), node(:folder, [], true)} end)}
    assert {:error, :source_graph_limit} = SourceInheritance.validate_graph(oversized)
  end

  test "own explicit zero wins independently; missing policy and nil inherit" do
    assert {:ok, %{classification_level: 0, clearance_level: 5, sources: sources}} =
             SourceInheritance.resolve(
               chain(),
               %{
                 ref(1) => %ResourcePolicy{
                   resource_type: "storage_entry",
                   resource_id: elem(ref(1), 1),
                   classification_level: 0
                 },
                 ref(2) => %{classification_level: 2, clearance_level: 5}
               },
               @defaults
             )

    assert sources == %{classification_level: [ref(1)], clearance_level: [ref(2)]}

    assert {:ok,
            %{
              classification_level: 9,
              clearance_level: 7,
              sources: %{classification_level: [target], clearance_level: [target]}
            }} =
             SourceInheritance.resolve(chain(), %{}, @defaults)

    assert target == ref(1)
  end

  test "each branch stops at its nearest explicit ancestor; missing branches do not contribute defaults" do
    target = ref(1)
    left = ref(2)
    right = ref(3)
    root = ref(4)

    g =
      graph(%{
        target => node(:file, [left, right]),
        left => node(:folder, [root]),
        right => node(:folder, [root]),
        root => node(:folder, [], true)
      })

    policies = %{left => %{classification_level: 2, clearance_level: nil}}

    assert {:ok,
            %{
              classification_level: 2,
              clearance_level: 7,
              sources: %{classification_level: [^left]}
            }} =
             SourceInheritance.resolve(g, policies, @defaults)

    assert {:ok, %{classification_level: 9, sources: %{classification_level: [^root]}}} =
             SourceInheritance.resolve(
               g,
               Map.put(policies, root, %{classification_level: 9, clearance_level: nil}),
               @defaults
             )
  end

  test "nested forks, convergence and tied maximum sources are deduplicated and sorted" do
    g =
      graph(%{
        ref(1) => node(:file, [ref(3), ref(2)]),
        ref(2) => node(:folder, [ref(4), ref(5)]),
        ref(3) => node(:folder, [ref(5)]),
        ref(4) => node(:folder, [], true),
        ref(5) => node(:folder, [], true)
      })

    policies = %{
      ref(2) => %{classification_level: nil, clearance_level: nil},
      ref(4) => %{classification_level: 8, clearance_level: 4},
      ref(5) => %{classification_level: 8, clearance_level: 4}
    }

    assert {:ok,
            %{
              classification_level: 8,
              clearance_level: 4,
              sources: %{classification_level: [a, b], clearance_level: [c, d]}
            }} =
             SourceInheritance.resolve(g, policies, @defaults)

    assert {a, b, c, d} == {ref(4), ref(5), ref(4), ref(5)}
  end

  test "folder target, independent fields, extraneous policy rows and external coordinates" do
    {:ok, parent} = ResourceRef.data_source("google_drive", 17, "parent/a")
    {:ok, target} = ResourceRef.data_source("google_drive", 17, "folder/b")
    g = graph(%{target => node(:folder, [parent]), parent => node(:folder, [], true)}, target)

    assert {:ok,
            %{
              resource: ^target,
              classification_level: 0,
              clearance_level: 4,
              sources: %{classification_level: [^target], clearance_level: [^parent]}
            }} =
             SourceInheritance.resolve(
               g,
               %{
                 target => %{classification_level: 0, clearance_level: nil},
                 parent => %{classification_level: nil, clearance_level: 4},
                 ref(99) => :ignored
               },
               @defaults
             )
  end

  test "malformed graphs cannot be bypassed by own override" do
    own = %{ref(1) => %{classification_level: 0, clearance_level: 0}}
    base = chain()

    bad = [
      %{base | resource: ref(9)},
      %{base | nodes: Map.put(base.nodes, ref(9), node(:folder, [], true))},
      %{base | nodes: Map.update!(base.nodes, ref(1), &%{&1 | parents: [ref(9)]})},
      %{base | nodes: Map.update!(base.nodes, ref(2), &%{&1 | parents: [ref(1)]})},
      %{base | nodes: Map.update!(base.nodes, ref(3), &%{&1 | parents: [ref(2)], root: false})},
      %{base | nodes: Map.update!(base.nodes, ref(1), &%{&1 | complete: false})},
      %{
        base
        | nodes:
            Map.update!(base.nodes, ref(2), &Map.put(&1, :deleted_at, ~U[2026-01-01 00:00:00Z]))
      },
      %{base | nodes: Map.update!(base.nodes, ref(3), &%{&1 | root: false})},
      %{base | nodes: Map.update!(base.nodes, ref(3), &%{&1 | kind: :file})},
      %{base | nodes: Map.update!(base.nodes, ref(2), &%{&1 | parents: [ref(2)]})},
      %{base | nodes: Map.update!(base.nodes, ref(1), &%{&1 | parents: [ref(2), ref(2)]})},
      %{base | nodes: Map.put(base.nodes, {"person", "1"}, node(:folder, [], true))},
      %{
        base
        | nodes: Map.put(base.nodes, {"storage_entry", "NOT-A-UUID"}, node(:folder, [], true))
      }
    ]

    for g <- bad,
        do: assert({:error, :invalid_source_graph} = SourceInheritance.resolve(g, own, @defaults))

    assert {:error, :invalid_source_graph} = SourceInheritance.resolve(%{}, own, @defaults)
  end

  test "external graphs cannot cross providers or configurations" do
    {:ok, a} = ResourceRef.data_source("google_drive", 1, "a")

    for {provider, config} <- [{"sharepoint", 1}, {"google_drive", 2}] do
      {:ok, b} = ResourceRef.data_source(provider, config, "b")

      assert {:error, :invalid_source_graph} =
               SourceInheritance.resolve(
                 graph(%{a => node(:file, [b]), b => node(:folder, [], true)}, a),
                 %{},
                 @defaults
               )
    end
  end

  test "all referenced policy rows and both defaults must be properly typed" do
    for value <- [-1, true, 1.5, "2", 2_147_483_648] do
      assert {:error, :invalid_policy} =
               SourceInheritance.resolve(
                 chain(),
                 %{ref(3) => %{classification_level: value, clearance_level: nil}},
                 @defaults
               )

      assert {:error, :invalid_confidentiality_defaults} =
               SourceInheritance.resolve(chain(), %{}, %{
                 classification_level: value,
                 clearance_level: 0
               })
    end

    assert {:error, :invalid_policy} =
             SourceInheritance.resolve(
               chain(),
               %{ref(2) => %{classification_level: 1}},
               @defaults
             )

    assert {:error, :invalid_policy} =
             SourceInheritance.resolve(chain(), %{ref(2) => "invalid"}, @defaults)

    assert {:error, :invalid_confidentiality_defaults} =
             SourceInheritance.resolve(chain(), %{}, %{classification_level: 0})
  end

  test "a policy struct must identify exactly the coordinate under which it was supplied" do
    target = ref(1)
    other = ref(2)

    assert {:error, :invalid_policy} =
             SourceInheritance.resolve(
               chain(),
               %{
                 target => %ResourcePolicy{
                   resource_type: "storage_entry",
                   resource_id: elem(other, 1),
                   classification_level: 0
                 }
               },
               @defaults
             )

    assert {:error, :invalid_policy} =
             SourceInheritance.resolve(
               chain(),
               %{
                 target => %ResourcePolicy{
                   resource_type: nil,
                   resource_id: nil,
                   classification_level: 0
                 }
               },
               @defaults
             )

    {:ok, external} = ResourceRef.data_source("google_drive", 11, "file")
    {:ok, other_config} = ResourceRef.data_source("google_drive", 12, "file")
    {:ok, other_provider} = ResourceRef.data_source("sharepoint", 11, "file")
    external_graph = graph(%{external => node(:folder, [], true)}, external)

    for {type, id} <- [other_config, other_provider, target] do
      assert {:error, :invalid_policy} =
               SourceInheritance.resolve(
                 external_graph,
                 %{
                   external => %ResourcePolicy{
                     resource_type: type,
                     resource_id: id,
                     classification_level: 0
                   }
                 },
                 @defaults
               )
    end

    assert {:ok, %{classification_level: 0, sources: %{classification_level: [^external]}}} =
             SourceInheritance.resolve(
               external_graph,
               %{
                 external => %ResourcePolicy{
                   resource_type: elem(external, 0),
                   resource_id: elem(external, 1),
                   classification_level: 0
                 }
               },
               @defaults
             )
  end

  test "plain level maps cannot smuggle conflicting coordinates" do
    for key <- [:resource_type, :resource_id, "resource_type", "resource_id"] do
      assert {:error, :invalid_policy} =
               SourceInheritance.resolve(
                 chain(),
                 %{
                   ref(1) =>
                     Map.put(%{classification_level: 0, clearance_level: nil}, key, "other")
                 },
                 @defaults
               )
    end
  end

  test "node maps reject hidden tombstones and unrecognized attributes before own override" do
    own = %{ref(1) => %{classification_level: 0, clearance_level: 0}}

    for attrs <- [
          %{"deleted_at" => ~U[2026-01-01 00:00:00Z]},
          %{"kind" => :folder},
          %{"deleted_at" => "tombstoned", deleted_at: nil},
          %{revision: "old"},
          %{source: :untrusted}
        ] do
      nodes = Map.update!(chain().nodes, ref(2), &Map.merge(&1, attrs))

      assert {:error, :invalid_source_graph} =
               SourceInheritance.resolve(graph(nodes), own, @defaults)
    end

    nodes = Map.update!(chain().nodes, ref(2), &Map.put(&1, :deleted_at, nil))

    assert {:ok, %{classification_level: 0}} =
             SourceInheritance.resolve(graph(nodes), own, @defaults)
  end

  test "bounded graph size, parent fanout and longest branch even when a shorter path is cached" do
    boundary_chain =
      Map.new(1..257, fn i ->
        {ref(i),
         node(
           if(i == 1, do: :file, else: :folder),
           if(i == 257, do: [], else: [ref(i + 1)]),
           i == 257
         )}
      end)

    assert {:ok, _} = SourceInheritance.resolve(graph(boundary_chain), %{}, @defaults)

    boundary_fanout = Map.new(2..257, fn i -> {ref(i), node(:folder, [], true)} end)

    assert {:ok, _} =
             SourceInheritance.resolve(
               graph(Map.put(boundary_fanout, ref(1), node(:file, Enum.map(2..257, &ref/1)))),
               %{},
               @defaults
             )

    full = Map.new(6..1000, fn i -> {ref(i), node(:folder, [], true)} end)

    full =
      Enum.reduce(2..5, full, fn i, acc ->
        Map.put(
          acc,
          ref(i),
          node(
            :folder,
            Enum.map(6..1000, & &1) |> Enum.chunk_every(249) |> Enum.at(i - 2) |> Enum.map(&ref/1)
          )
        )
      end)

    full = Map.put(full, ref(1), node(:file, Enum.map(2..5, &ref/1)))
    assert {:ok, _} = SourceInheritance.resolve(graph(full), %{}, @defaults)

    long =
      Map.new(1..258, fn i ->
        {ref(i),
         node(
           if(i == 1, do: :file, else: :folder),
           if(i == 258, do: [], else: [ref(i + 1)]),
           i == 258
         )}
      end)

    assert {:error, :source_graph_limit} =
             SourceInheritance.resolve(
               graph(long),
               %{ref(1) => %{classification_level: 0, clearance_level: 0}},
               @defaults
             )

    nodes = Map.new(2..258, fn i -> {ref(i), node(:folder, [], true)} end)

    assert {:error, :source_graph_limit} =
             SourceInheritance.resolve(
               graph(Map.put(nodes, ref(1), node(:file, Enum.map(2..258, &ref/1)))),
               %{},
               @defaults
             )

    thousand =
      Map.new(1..1000, fn i ->
        {ref(i),
         node(
           if(i == 1, do: :file, else: :folder),
           if(i == 1000, do: [], else: [ref(i + 1)]),
           i == 1000
         )}
      end)

    assert {:error, :source_graph_limit} =
             SourceInheritance.resolve(graph(thousand), %{}, @defaults)

    assert {:error, :source_graph_limit} =
             SourceInheritance.resolve(
               graph(Map.put(thousand, ref(1001), node(:folder, [], true))),
               %{},
               @defaults
             )

    short_and_long =
      Map.put(
        Map.new(2..258, fn i ->
          {ref(i), node(:folder, if(i == 258, do: [], else: [ref(i + 1)]), i == 258)}
        end),
        ref(1),
        node(:file, [ref(258), ref(2)])
      )

    assert {:error, :source_graph_limit} =
             SourceInheritance.resolve(graph(short_and_long), %{}, @defaults)
  end

  property "parent order and map insertion order do not change results" do
    check all(left <- integer(0..20), right <- integer(0..20), reverse? <- boolean()) do
      parents = if reverse?, do: [ref(3), ref(2)], else: [ref(2), ref(3)]

      pairs = [
        {ref(1), node(:file, parents)},
        {ref(2), node(:folder, [], true)},
        {ref(3), node(:folder, [], true)}
      ]

      policies = %{
        ref(2) => %{classification_level: left, clearance_level: right},
        ref(3) => %{classification_level: right, clearance_level: left}
      }

      assert {:ok, result} =
               SourceInheritance.resolve(
                 graph(Map.new(if(reverse?, do: Enum.reverse(pairs), else: pairs))),
                 policies,
                 @defaults
               )

      assert result.classification_level == max(left, right)
      assert result.clearance_level == max(left, right)

      assert result.sources.classification_level ==
               if(left == right,
                 do: [ref(2), ref(3)],
                 else: [if(left > right, do: ref(2), else: ref(3))]
               )
    end
  end

  property "changing only clearance cannot affect classification or its provenance" do
    check all(classification <- integer(0..20), clearance <- integer(0..20)) do
      policies = %{ref(2) => %{classification_level: classification, clearance_level: nil}}
      assert {:ok, original} = SourceInheritance.resolve(chain(), policies, @defaults)

      assert {:ok, changed} =
               SourceInheritance.resolve(
                 chain(),
                 put_in(policies[ref(2)].clearance_level, clearance),
                 @defaults
               )

      assert {original.classification_level, original.sources.classification_level} ==
               {changed.classification_level, changed.sources.classification_level}

      assert changed.clearance_level == clearance
    end
  end
end
