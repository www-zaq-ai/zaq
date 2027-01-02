Code.require_file("../../scripts/lib/extension_proto.exs", __DIR__)

defmodule Zaq.Scripts.ExtensionProtoTest do
  use ExUnit.Case, async: true

  alias Google.Protobuf.FileDescriptorSet
  alias Zaq.Scripts.ExtensionProto

  @moduletag :protobuf

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "zaq-proto-test-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    schema = Path.join(root, "schema")
    output = Path.join(root, "bindings")
    File.mkdir_p!(schema)
    File.cp!("priv/proto/gateway.proto", Path.join(schema, "gateway.proto"))
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, schema: schema, output: output, opts: [schema_dir: schema, output_dir: output]}
  end

  test "generation is deterministic and clean checking does not write", %{
    opts: opts,
    output: output
  } do
    assert :ok = ExtensionProto.run(opts)
    original = contents(output)
    assert map_size(original) == 94
    assert :ok = ExtensionProto.run(Keyword.put(opts, :check, true))
    assert :ok = ExtensionProto.run(opts)
    assert contents(output) == original
  end

  test "checking detects edited, missing and obsolete generated files without writes", %{
    opts: opts,
    output: output
  } do
    ExtensionProto.run(opts)
    [first, second | _] = output |> contents() |> Map.keys() |> Enum.sort()
    File.write!(Path.join(output, first), "# edited\n", [:append])
    File.rm!(Path.join(output, second))
    File.cp!(Path.join(output, first), Path.join(output, "obsolete.pb.ex"))
    original = contents(output)

    assert_raise Mix.Error, ~r/stale/, fn ->
      ExtensionProto.run(Keyword.put(opts, :check, true))
    end

    assert contents(output) == original
    assert :ok = ExtensionProto.run(opts)
    refute File.exists?(Path.join(output, "obsolete.pb.ex"))
  end

  test "consolidated UI fields use fresh tags and preserve submission and reply presence", %{
    root: root,
    schema: schema
  } do
    path = Path.join(root, "gateway.descriptor.pb")

    {output, status} =
      System.cmd(
        "protoc",
        ["-I", schema, "--descriptor_set_out=#{path}", Path.join(schema, "gateway.proto")],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert %FileDescriptorSet{file: [file]} = path |> File.read!() |> FileDescriptorSet.decode()
    messages = Map.new(file.message_type, &{&1.name, &1})

    assert_reserved(messages, "ZaqEnvelope", [{41, "license_request"}])
    assert_reserved(messages, "GatewayEnvelope", [{41, "license_reply"}])
    refute Map.has_key?(messages, "LicenseRequest")
    refute Map.has_key?(messages, "LicenseReply")

    assert_reserved(messages, "UiProvider", [
      {2, "contributions"},
      {3, "pages"},
      {4, "menu_entries"},
      {5, "config_tabs"}
    ])

    assert_reserved(messages, "UiNode", [{6, "input"}, {9, "layout"}, {15, nil}])
    assert_reserved(messages, "UiInteract", [{11, "file"}])
    assert_reserved(messages, "UiConfirmation", [{2, "confirm"}, {3, "accept"}])
    assert_reserved(messages, "UiReply", [{1, "mutation"}, {12, "result"}, {13, "error"}])

    node = Map.new(messages["UiNode"].field, &{&1.number, &1})
    assert %{name: "binding", type_name: ".gateway.v1.UiBinding"} = node[18]
    assert %{name: "grid_columns", proto3_optional: true} = node[19]

    submission = Map.new(messages["UiInteract"].field, &{&1.number, &1})
    assert %{name: "values", oneof_index: arm} = submission[10]

    assert %{name: "file_payload", type_name: ".gateway.v1.UiPayload", oneof_index: ^arm} =
             submission[12]

    assert Enum.at(messages["UiInteract"].oneof_decl, arm).name == "submission"

    reply = Map.new(messages["UiReply"].field, &{&1.number, &1})
    assert %{name: "manifest", oneof_index: outcome} = reply[10]
    assert Enum.at(messages["UiReply"].oneof_decl, outcome).name == "outcome"

    for {number, name} <- [{16, "validation_present"}, {19, "ack"}, {21, "close_drawer"}] do
      assert %{name: ^name, type: :TYPE_BOOL, oneof_index: ^outcome} = reply[number]
    end

    assert %{name: "mutation_status", proto3_optional: true, oneof_index: receipt} = reply[2]
    refute receipt == outcome
    assert %{name: "item_outcomes", label: :LABEL_REPEATED, oneof_index: nil} = reply[3]
    assert %{name: "field_outcomes", label: :LABEL_REPEATED, oneof_index: nil} = reply[22]
  end

  test "new RPCs, messages, nested types and imported types regenerate without a file allowlist",
       %{opts: opts, schema: schema, output: output} do
    ExtensionProto.run(opts)

    File.write!(Path.join(schema, "shared.proto"), """
    syntax = "proto3";
    package gateway.v1;
    message Details { enum Mode { UNKNOWN = 0; READY = 1; } Mode mode = 1; }
    """)

    File.write!(Path.join(schema, "gateway.proto"), """
    syntax = "proto3";
    package gateway.v1;
    import "shared.proto";
    service Gateway { rpc Health(HealthRequest) returns (HealthResponse); rpc Ready(HealthRequest) returns (Details); }
    message HealthRequest {}
    message HealthResponse { string status = 1; Details details = 2; }
    """)

    assert_raise Mix.Error, ~r/stale/, fn ->
      ExtensionProto.run(Keyword.put(opts, :check, true))
    end

    assert :ok = ExtensionProto.run(opts)
    generated = contents(output)
    assert map_size(generated) == 6
    assert generated["gateway/v1/gateway/service.pb.ex"] =~ ":Ready"
    assert generated["gateway/v1/health_response.pb.ex"] =~ "field(:details"
    assert :ok = ExtensionProto.run(Keyword.put(opts, :check, true))
  end

  test "invalid schemas cannot modify existing bindings", %{
    opts: opts,
    schema: schema,
    output: output
  } do
    ExtensionProto.run(opts)
    original = contents(output)
    File.write!(Path.join(schema, "gateway.proto"), "invalid protobuf")
    assert_raise Mix.Error, ~r/protoc failed/, fn -> ExtensionProto.run(opts) end
    assert contents(output) == original
  end

  test "unowned files are not overwritten or removed", %{opts: opts, output: output} do
    File.mkdir_p!(output)
    File.write!(Path.join(output, "handwritten.pb.ex"), "# user work\n")
    assert_raise Mix.Error, ~r/unowned/, fn -> ExtensionProto.run(opts) end
    assert File.read!(Path.join(output, "handwritten.pb.ex")) == "# user work\n"
  end

  test "missing and incompatible compilers fail with a useful diagnostic", %{
    opts: opts,
    root: root
  } do
    assert_raise Mix.Error, ~r/protoc.*not found/, fn ->
      ExtensionProto.run(Keyword.put(opts, :protoc, Path.join(root, "absent")))
    end

    compiler = Path.join(root, "wrong-protoc")
    File.write!(compiler, "#!/bin/sh\necho 'libprotoc 0.0'\n")
    File.chmod!(compiler, 0o700)

    version = "priv/proto/protoc.version" |> File.read!() |> String.trim()

    assert_raise Mix.Error, "Expected protoc #{version}, got: libprotoc 0.0", fn ->
      ExtensionProto.run(Keyword.put(opts, :protoc, compiler))
    end
  end

  test "an output symlink cannot redirect generation", %{opts: opts, output: output, root: root} do
    target = Path.join(root, "user-directory")
    File.mkdir!(target)
    File.ln_s!(target, output)
    assert_raise Mix.Error, ~r/unowned output path/, fn -> ExtensionProto.run(opts) end
    assert File.ls!(target) == []
  end

  defp contents(directory) do
    directory
    |> Path.join("**/*.pb.ex")
    |> Path.wildcard()
    |> Map.new(fn path -> {Path.relative_to(path, directory), File.read!(path)} end)
  end

  defp assert_reserved(messages, name, fields) do
    message = Map.fetch!(messages, name)

    for {number, field} <- fields do
      assert Enum.any?(message.reserved_range, &(&1.start <= number and number < &1.end)),
             "#{name} must reserve tag #{number}"

      if field do
        assert field in message.reserved_name, "#{name} must reserve #{field}"
      end
    end
  end
end
