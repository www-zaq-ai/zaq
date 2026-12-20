defmodule Zaq.Channels.GoogleDriveAncestryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Jido.Connect.Google.Drive.Normalizer
  alias Zaq.Channels.JidoConnectBridge.GoogleDriveAncestry
  alias Zaq.Contracts.Record

  @folder "application/vnd.google-apps.folder"

  test "invalid scope and malformed owner records refuse without provider reads" do
    target = file("file", ["folder"])

    for config_id <- [nil, "0", "01", "not-a-config"] do
      assert {:error, :hierarchy_unavailable} =
               GoogleDriveAncestry.resolve(config_id, target, reader(%{}))
    end

    for invalid <- [nil, %{target | raw: nil}, %{target | attributes: nil}] do
      assert {:error, :hierarchy_unavailable} =
               GoogleDriveAncestry.resolve(42, invalid, reader(%{}))
    end

    refute_received {:metadata_read, _}
  end

  test "a root alias that becomes inaccessible during final validation invalidates the proof" do
    files = %{
      "file" => file("file", ["root-id"]),
      "root-id" => folder("root-id", []),
      "root" => folder("root-id", [])
    }

    fetch = fn params ->
      if params["file_id"] == "root" do
        count = Process.get(:root_alias_reads, 0)
        Process.put(:root_alias_reads, count + 1)
        if count == 0, do: reader(files).(params), else: {:error, :not_found}
      else
        reader(files).(params)
      end
    end

    assert {:error, :hierarchy_unavailable} =
             GoogleDriveAncestry.resolve(42, files["file"], fetch)

    assert Process.get(:root_alias_reads) == 2
  end

  test "fresh metadata yields direct edges, a certified native root and scoped native permission coordinates" do
    files = %{
      "file" => file("file", ["folder"]),
      "folder" => folder("folder", ["root-id"]),
      "root-id" => folder("root-id", []),
      "root" => folder("root-id", [])
    }

    assert {:ok, proof} = GoogleDriveAncestry.resolve(42, files["file"], reader(files))

    assert proof.resource == %{
             provider: "google_drive",
             config_id: "42",
             provider_record_id: "file"
           }

    assert proof.record.id == "file"
    assert proof.record.parent_ids == ["folder"]
    assert proof.record.attributes["parent_revision"] == proof.parent_revision
    assert proof.parent_revision =~ ~r/\A[0-9a-f]{64}\z/
    assert Enum.map(proof.nodes, & &1.native_id) == ["file", "folder", "root-id"]
    assert Enum.find(proof.nodes, &(&1.native_id == "root-id")).root
    assert Enum.all?(proof.nodes, & &1.complete)
    assert Enum.all?(proof.nodes, &(not Map.has_key?(&1, :content)))
    assert_received {:metadata_read, %{"file_id" => "folder", "supports_all_drives" => true}}
    assert_received {:metadata_read, %{"file_id" => "root"}}
  end

  test "a shared-drive root is certified by the provider's native drive ID rather than a display path" do
    leaf = file("file", ["drive-id"], %{"driveId" => "drive-id"})
    root = folder("drive-id", [], %{"driveId" => "drive-id"})

    assert {:ok, proof} =
             GoogleDriveAncestry.resolve(
               "42",
               leaf,
               reader(%{"file" => leaf, "drive-id" => root})
             )

    assert Enum.find(proof.nodes, &(&1.native_id == "drive-id")).root
    refute_received {:metadata_read, %{"file_id" => "root"}}
  end

  test "connector-normalized missing parents cannot impersonate an empty native root" do
    orphan = metadata(%{"id" => "orphan", "mimeType" => "text/plain"})
    assert orphan.parent_ids == []
    files = %{"orphan" => orphan, "root" => folder("real-root", [])}

    assert {:error, :hierarchy_unavailable} =
             GoogleDriveAncestry.resolve(42, orphan, reader(files))
  end

  test "cycles, inaccessible or deleted ancestors, non-folder parents and identity swaps refuse" do
    cases = [
      %{"file" => file("file", ["a"]), "a" => folder("a", ["b"]), "b" => folder("b", ["a"])},
      %{"file" => file("file", ["missing"])},
      %{
        "file" => file("file", ["deleted"]),
        "deleted" => folder("deleted", [], %{"trashed" => true})
      },
      %{"file" => file("file", ["not-folder"]), "not-folder" => file("not-folder", ["root-id"])},
      %{"file" => file("file", ["requested"]), "requested" => folder("different-id", [])}
    ]

    for files <- cases do
      assert {:error, :hierarchy_unavailable} =
               GoogleDriveAncestry.resolve(42, files["file"], reader(files))
    end
  end

  test "a changing parent graph fails final revalidation instead of publishing a mixed snapshot" do
    leaf = file("file", ["folder"])

    files = %{
      "file" => leaf,
      "folder" => folder("folder", ["root-id"]),
      "root-id" => folder("root-id", []),
      "root" => folder("root-id", [])
    }

    {:ok, counter} = Agent.start_link(fn -> 0 end)

    fetch = fn params ->
      if params["file_id"] == "file" do
        count = Agent.get_and_update(counter, &{&1, &1 + 1})
        {:ok, %{record: if(count == 0, do: file("file", ["other"]), else: leaf)}}
      else
        reader(files).(params)
      end
    end

    assert {:error, :hierarchy_unavailable} = GoogleDriveAncestry.resolve(42, leaf, fetch)
  end

  property "direct parent order cannot change the complete multi-parent graph or revision" do
    files = %{
      "a" => folder("a", ["root-id"]),
      "b" => folder("b", ["root-id"]),
      "root-id" => folder("root-id", []),
      "root" => folder("root-id", [])
    }

    expected_leaf = file("file", ["a", "b"])

    {:ok, expected} =
      GoogleDriveAncestry.resolve(
        42,
        expected_leaf,
        reader(Map.put(files, "file", expected_leaf))
      )

    check all(parents <- shuffle(["a", "b"]), max_runs: 20) do
      leaf = file("file", parents)

      assert {:ok, actual} =
               GoogleDriveAncestry.resolve(42, leaf, reader(Map.put(files, "file", leaf)))

      assert actual.parent_revision == expected.parent_revision
      assert actual.nodes == expected.nodes
    end
  end

  test "bounded traversal cannot silently shorten deep or oversized graphs" do
    files = for i <- 0..257, into: %{}, do: {"n#{i}", folder("n#{i}", ["n#{i + 1}"])}
    leaf = file("file", ["n0"])
    assert {:error, :hierarchy_limit} = GoogleDriveAncestry.resolve(42, leaf, reader(files))
  end

  test "a cached shared ancestor cannot hide the longest parent path" do
    shared =
      for i <- 0..109, into: %{} do
        {"shared#{i}",
         folder("shared#{i}", [if(i == 109, do: "root-id", else: "shared#{i + 1}")])}
      end

    long =
      for i <- 0..149, into: %{} do
        {"long#{i}", folder("long#{i}", [if(i == 149, do: "shared0", else: "long#{i + 1}")])}
      end

    leaf = file("file", ["a-short", "z-long"])
    root = folder("root-id", [])

    files =
      Map.merge(shared, long)
      |> Map.merge(%{
        "a-short" => folder("a-short", ["shared0"]),
        "z-long" => folder("z-long", ["long0"]),
        "root-id" => root,
        "root" => root
      })

    assert {:error, :hierarchy_limit} = GoogleDriveAncestry.resolve(42, leaf, reader(files))
  end

  test "a real DAG join reads each native parent only once during collection" do
    leaf = file("file", ["a", "b"])
    root = folder("root-id", [])

    files = %{
      "file" => leaf,
      "a" => folder("a", ["shared"]),
      "b" => folder("b", ["shared"]),
      "shared" => folder("shared", ["root-id"]),
      "root-id" => root,
      "root" => root
    }

    assert {:ok, _} = GoogleDriveAncestry.resolve(42, leaf, reader(files))
    reads = collect_metadata_reads([])

    assert Enum.frequencies(reads) == %{
             "a" => 2,
             "b" => 2,
             "shared" => 2,
             "root-id" => 2,
             "file" => 1,
             "root" => 2
           }
  end

  test "256 direct parents succeed, while the 257th refuses before any metadata IO" do
    root = folder("root-id", [])
    parents = for i <- 1..256, do: "p#{i}"
    leaf = file("file", parents)
    files = Map.new(parents, &{&1, folder(&1, ["root-id"])})
    files = Map.merge(files, %{"root-id" => root, "root" => root, "file" => leaf})
    assert {:ok, proof} = GoogleDriveAncestry.resolve(42, leaf, reader(files))
    assert length(proof.nodes) == 258
    collect_metadata_reads([])

    assert {:error, :hierarchy_limit} =
             GoogleDriveAncestry.resolve(42, file("file", parents ++ ["p257"]), reader(files))

    refute_received {:metadata_read, _}
  end

  test "exactly 1,000 distinct nodes succeed and the next node is refused before fetch" do
    {leaf, files} = wide_graph(2)
    assert {:ok, proof} = GoogleDriveAncestry.resolve(42, leaf, reader(files))
    assert length(proof.nodes) == 1_000
    collect_metadata_reads([])

    {leaf, files} = wide_graph(3)
    assert {:error, :hierarchy_limit} = GoogleDriveAncestry.resolve(42, leaf, reader(files))
    reads = collect_metadata_reads([])
    assert length(Enum.uniq(reads -- ["root"])) <= 1_000
    assert Enum.frequencies(reads)["root"] == 1
  end

  test "a changed canonical personal root alias refuses final proof" do
    leaf = file("file", ["root-id"])
    root = folder("root-id", [])
    {:ok, count} = Agent.start_link(fn -> 0 end)

    fetch = fn params ->
      if params["file_id"] == "root" do
        attempt = Agent.get_and_update(count, &{&1, &1 + 1})
        {:ok, %{record: if(attempt == 0, do: root, else: folder("other-root", []))}}
      else
        reader(%{"root-id" => root, "file" => leaf}).(params)
      end
    end

    assert {:error, :hierarchy_unavailable} = GoogleDriveAncestry.resolve(42, leaf, fetch)
  end

  test "shared descendants cannot mix drive namespaces or use a personal root" do
    leaf = file("file", ["other"], %{"driveId" => "drive-id"})
    other = folder("other", [], %{"driveId" => "other"})

    assert {:error, :hierarchy_unavailable} =
             GoogleDriveAncestry.resolve(42, leaf, reader(%{"other" => other}))

    refute_received {:metadata_read, %{"file_id" => "root"}}
  end

  test "trashed targets, missing MIME and self-parent metadata cannot prove ancestry" do
    for leaf <- [
          file("file", [], %{"trashed" => true}),
          metadata(%{"id" => "file", "parents" => []}),
          file("file", ["file"])
        ] do
      assert {:error, :hierarchy_unavailable} = GoogleDriveAncestry.resolve(42, leaf, reader(%{}))
    end
  end

  test "direct parent and distinct node limits fail without a partial graph" do
    many = for i <- 1..257, do: "p#{i}"

    assert {:error, :hierarchy_limit} =
             GoogleDriveAncestry.resolve(42, file("file", many), reader(%{}))

    root = folder("root-id", [])

    levels =
      Enum.reduce(1..4, %{}, fn level, acc ->
        Enum.reduce(1..250, acc, fn index, nodes ->
          next = if level == 4, do: "root-id", else: "l#{level + 1}-#{index}"
          Map.put(nodes, "l#{level}-#{index}", folder("l#{level}-#{index}", [next]))
        end)
      end)

    leaf = file("file", for(i <- 1..250, do: "l1-#{i}"))

    assert {:error, :hierarchy_limit} =
             GoogleDriveAncestry.resolve(
               42,
               leaf,
               reader(Map.merge(levels, %{"root-id" => root, "root" => root}))
             )
  end

  test "display renames do not change security revisions and final record comes from owner refresh" do
    root = folder("root-id", [])
    leaf = file("file", ["root-id"])
    files = %{"file" => leaf, "root-id" => root, "root" => root}
    {:ok, before} = GoogleDriveAncestry.resolve(42, leaf, reader(files))
    renamed = file("file", ["root-id"], %{"name" => "renamed"})

    renamed_files = %{
      files
      | "file" => renamed,
        "root-id" => folder("root-id", [], %{"name" => "new root"}),
        "root" => folder("root-id", [], %{"name" => "new root"})
    }

    {:ok, after_rename} = GoogleDriveAncestry.resolve(42, leaf, reader(renamed_files))
    assert before.parent_revision == after_rename.parent_revision
    assert before.nodes == after_rename.nodes
    assert after_rename.record.name == "renamed"
  end

  defp reader(files) do
    caller = self()

    fn params ->
      send(caller, {:metadata_read, params})
      assert params["fields"] =~ "parents"
      assert params["fields"] =~ "trashed"
      assert params["fields"] =~ "driveId"

      case Map.fetch(files, params["file_id"]) do
        {:ok, record} -> {:ok, %{record: record}}
        :error -> {:error, :not_found}
      end
    end
  end

  defp collect_metadata_reads(reads) do
    receive do
      {:metadata_read, %{"file_id" => id}} -> collect_metadata_reads([id | reads])
    after
      0 -> Enum.reverse(reads)
    end
  end

  defp wide_graph(last_branch_length) do
    parents = for branch <- 1..250, do: "branch#{branch}-1"
    leaf = file("file", parents)
    root = folder("root-id", [])

    folders =
      for branch <- 1..250,
          level <- 1..if(branch == 250, do: last_branch_length, else: 4),
          into: %{} do
        id = "branch#{branch}-#{level}"
        last = if branch == 250, do: last_branch_length, else: 4
        parent = if level == last, do: "root-id", else: "branch#{branch}-#{level + 1}"
        {id, folder(id, [parent])}
      end

    {leaf, Map.merge(folders, %{"root-id" => root, "root" => root, "file" => leaf})}
  end

  defp file(id, parents, extra \\ %{}),
    do:
      metadata(Map.merge(%{"id" => id, "mimeType" => "text/plain", "parents" => parents}, extra))

  defp folder(id, parents, extra \\ %{}),
    do: metadata(Map.merge(%{"id" => id, "mimeType" => @folder, "parents" => parents}, extra))

  defp metadata(raw) do
    {:ok, normalized} = Normalizer.file(Map.put_new(raw, "name", raw["id"]))
    payload = Map.from_struct(normalized)
    parents = payload.parents

    %Record{
      id: payload.file_id,
      name: payload.name,
      kind: if(payload.mime_type == @folder, do: :folder, else: :file),
      mime_type: payload.mime_type,
      parent_id: List.first(parents),
      parent_ids: parents,
      attributes: %{},
      raw: payload
    }
  end
end
