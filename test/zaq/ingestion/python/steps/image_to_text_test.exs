defmodule Zaq.Ingestion.Python.Steps.ImageToTextTest do
  use Zaq.DataCase, async: false

  @moduletag capture_log: true

  alias Zaq.Ingestion.Python.Runner
  alias Zaq.Ingestion.Python.Steps.ImageToText
  alias Zaq.QueryRecorder
  alias Zaq.SystemConfigFixtures

  test "Office prompt overrides skip the active template query" do
    for {opts, expected} <- [
          {[prompt: "Read the chart"], "Read the chart"},
          {[prompt_mode: "transcribe"], nil},
          {[prompt: "Read the chart", prompt_mode: "transcribe"], "Read the chart"}
        ] do
      assert {{:ok, vision}, queries} =
               QueryRecorder.capture(fn ->
                 ImageToText.office_document_options([api_key: "test-key"] ++ opts)
               end)

      assert vision[:prompt] == expected
      refute Enum.any?(queries, &(&1.source == "prompt_templates"))
    end
  end

  test "Office defaults and PDF conversion still load the active template" do
    assert {{:ok, office}, office_queries} =
             QueryRecorder.capture(fn ->
               ImageToText.office_document_options(api_key: "test-key")
             end)

    assert {{:ok, pdf}, pdf_queries} =
             QueryRecorder.capture(fn ->
               ImageToText.document_options(api_key: "test-key", prompt_mode: "transcribe")
             end)

    assert Enum.any?(office_queries, &(&1.source == "prompt_templates"))
    assert Enum.any?(pdf_queries, &(&1.source == "prompt_templates"))
    assert is_binary(office[:prompt])
    assert pdf[:prompt] == office[:prompt]
  end

  # ---------------------------------------------------------------------------
  # run/3 — delegates to Runner.run/2 with flag-style args
  # ---------------------------------------------------------------------------

  describe "run/3" do
    test "passes folder, output, options, and progress callback to the script", %{
      tmp_dir: tmp_dir
    } do
      with_fake_image_to_text_script(expected_api_key: "test-api-key")

      output = Path.join(tmp_dir, "descriptions.json")
      test_pid = self()

      assert {:ok, returned_output} =
               ImageToText.run("/tmp/images", output,
                 api_key: "test-api-key",
                 endpoint: "https://vision.example.test/v1",
                 model: "vision-model",
                 prompt: "Describe the image",
                 on_progress: fn payload -> send(test_pid, {:progress, payload}) end
               )

      assert_receive {:progress, %{"stage" => "image_to_text", "status" => "completed"}}
      assert returned_output =~ "ARGS:"
      assert returned_output =~ "--folder /tmp/images"
      assert returned_output =~ "--output #{output}"
      assert returned_output =~ "--api-key [REDACTED]"
      refute returned_output =~ "test-api-key"
      assert returned_output =~ "--api-url https://vision.example.test/v1"
      assert returned_output =~ "--model vision-model"
      assert returned_output =~ "--prompt Describe the image"
    end

    test "returns {:error, _} when script is absent (no real Python env)" do
      refute File.exists?(Path.join(Runner.scripts_dir(), "image_to_text.py"))
      result = ImageToText.run("/tmp/images", "/tmp/descriptions.json", "test-api-key")
      assert match?({:error, _}, result)
    end

    test "returns a two-element tagged tuple" do
      result =
        ImageToText.run(
          "/tmp/nonexistent_images",
          "/tmp/nonexistent_descriptions.json",
          "some-key"
        )

      assert match?({:ok, _}, result) or match?({:error, _}, result)
    end

    test "does not raise for any string arguments" do
      result = ImageToText.run("", "", "")
      assert elem(result, 0) in [:ok, :error]
    end
  end

  describe "run_single/3" do
    test "passes single image, output, and options to the script", %{tmp_dir: tmp_dir} do
      with_fake_image_to_text_script(expected_api_key: "test-api-key")

      output = Path.join(tmp_dir, "single.json")

      assert {:ok, returned_output} =
               ImageToText.run_single("/tmp/image.png", output,
                 api_key: "test-api-key",
                 endpoint: "https://vision.example.test/v1",
                 model: "vision-model",
                 prompt: "Describe one"
               )

      assert returned_output =~ "ARGS:/tmp/image.png"
      assert returned_output =~ "--output #{output}"
      assert returned_output =~ "--api-key [REDACTED]"
      refute returned_output =~ "test-api-key"
      assert returned_output =~ "--api-url https://vision.example.test/v1"
      assert returned_output =~ "--model vision-model"
      assert returned_output =~ "--prompt Describe one"
    end

    test "returns {:error, _} when script is absent (no real Python env)" do
      refute File.exists?(Path.join(Runner.scripts_dir(), "image_to_text.py"))
      result = ImageToText.run_single("/tmp/image.png", "/tmp/descriptions.json", "test-api-key")
      assert match?({:error, _}, result)
    end

    test "returns a two-element tagged tuple" do
      result = ImageToText.run_single("/tmp/nonexistent.jpg", "/tmp/output.json", "some-key")
      assert match?({:ok, _}, result) or match?({:error, _}, result)
    end
  end

  test "single images and folders receive shared vision flags without Office flags" do
    with_fake_image_to_text_script()

    opts = [
      model: "vision-model",
      clean: false,
      describe_images: true,
      request_timeout: 5,
      images_dir: "assets",
      report: "result.json",
      report_folder: "reports",
      quiet: true
    ]

    for run <- [&ImageToText.run/3, &ImageToText.run_single/3] do
      assert {:ok, output} = run.("input", "output.json", opts)
      assert output =~ "--model vision-model"
      assert output =~ "--no-clean"

      for flag <-
            ~w(--describe-images --request-timeout --images-dir --report --report-folder --quiet) do
        refute flag in String.split(output)
      end
    end
  end

  test "Office converters retain shared vision flags and mode-specific options" do
    with_fake_image_to_text_script()
    scripts = Runner.scripts_dir()

    for script <- ~w(docx_to_md.py pptx_to_md.py xlsx_to_md.py) do
      File.cp!(Path.join(scripts, "image_to_text.py"), Path.join(scripts, script))
      opts = [describe_images: true, model: "vision-model", request_timeout: 5, quiet: true]

      assert {:ok, output} =
               ImageToText.run_converter(script, ["input"], [report: "result.json"] ++ opts)

      assert output =~ "--model vision-model"
      assert output =~ "--describe-images"
      assert output =~ "--request-timeout 5"
      assert output =~ "--report result.json"
      assert output =~ "--quiet"

      assert {:ok, output} =
               ImageToText.run_converter(
                 script,
                 ["--input-folder", "input"],
                 [report_folder: "reports"] ++ opts
               )

      assert output =~ "--report-folder reports"
      assert {:ok, output} = ImageToText.run_converter(script, ["input"], images_dir: "assets")
      assert output =~ "--images-dir assets"
    end
  end

  test "rejects stdin for single images and folders" do
    opts = [system_prompt_file: "/tmp/prompt.txt", system_prompt_file: "-"]

    assert {:error, :unsupported_prompt_stdin} =
             ImageToText.run_single("/tmp/image.png", "/tmp/descriptions.json", opts)

    assert {:error, :unsupported_prompt_stdin} =
             ImageToText.run("/tmp/images", "/tmp/descriptions.json", system_prompt_file: "-")
  end

  test "redacts a key inherited by Python without sending it as an argument" do
    variable = "SCALEWAY_API_KEY"
    previous = System.get_env(variable)
    System.put_env(variable, "synthetic-python-key")

    on_exit(fn ->
      if previous, do: System.put_env(variable, previous), else: System.delete_env(variable)
    end)

    File.write!(Path.join(Runner.scripts_dir(), "image_to_text.py"), """
    import os
    import sys

    key = os.environ["SCALEWAY_API_KEY"]
    assert key not in sys.argv
    print("provider rejected " + key, file=sys.stderr)
    sys.exit(23)
    """)

    for opts <- [[], [api_key: ""]] do
      assert {:error, %{exit_code: 23, output: "provider rejected [REDACTED]"}} =
               ImageToText.run_single("/tmp/image.png", "/tmp/descriptions.json", opts)
    end
  end

  describe "ping/0" do
    test "returns :ok when configured script ping succeeds" do
      with_fake_image_to_text_script()

      SystemConfigFixtures.seed_image_to_text_config(%{
        api_key: "ping-key",
        endpoint: "https://ping.test/v1"
      })

      assert :ok = ImageToText.ping()
    end

    test "returns script output when configured script ping fails" do
      with_fake_image_to_text_script(exit_on_ping: 23)

      SystemConfigFixtures.seed_image_to_text_config(%{
        api_key: "ping-key",
        endpoint: "https://ping.test/v1"
      })

      assert {:error, output} = ImageToText.ping()
      assert output =~ "ARGS:--ping"
    end
  end

  setup do
    # Missing-script cases own an empty directory. Success cases add their script
    # below, so neither path depends on the bundled Python environment.
    with_temp_scripts_dir()

    tmp_dir =
      Path.join(System.tmp_dir!(), "zaq_image_to_text_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)
    {:ok, tmp_dir: tmp_dir}
  end

  # Points Runner.scripts_dir/0 at a throwaway temp directory (via the
  # :scripts_dir config override) and writes the fake script there, so tests
  # never mutate the bundled priv/python/crawler-ingest tree.
  defp with_fake_image_to_text_script(opts \\ []) do
    scripts_dir = Runner.scripts_dir()
    path = Path.join(scripts_dir, "image_to_text.py")

    exit_on_ping = Keyword.get(opts, :exit_on_ping, 0)
    expected_api_key = Jason.encode!(Keyword.get(opts, :expected_api_key, ""))

    File.write!(path, """
    import sys

    expected_api_key = #{expected_api_key}
    if expected_api_key:
        assert sys.argv[sys.argv.index("--api-key") + 1] == expected_api_key
    print("ARGS:" + " ".join(sys.argv[1:]))
    print('ZAQ_PROGRESS {"stage": "image_to_text", "status": "completed"}')
    if "--ping" in sys.argv:
        sys.exit(#{exit_on_ping})
    sys.exit(0)
    """)
  end

  defp with_temp_scripts_dir do
    scripts_dir =
      Path.join(System.tmp_dir!(), "zaq_scripts_#{System.unique_integer([:positive])}")

    File.mkdir_p!(scripts_dir)
    previous = Application.get_env(:zaq, Runner)
    Application.put_env(:zaq, Runner, scripts_dir: scripts_dir)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:zaq, Runner, previous),
        else: Application.delete_env(:zaq, Runner)

      File.rm_rf!(scripts_dir)
    end)

    scripts_dir
  end
end
