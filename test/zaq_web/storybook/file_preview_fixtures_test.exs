defmodule ZaqWeb.Storybook.FilePreviewFixturesTest do
  use ExUnit.Case, async: true

  alias ZaqWeb.Storybook.FilePreviewFixtures

  @sample_mtime ~U[2024-03-15 09:22:07Z]

  test "markdown fixture provides the inline and modal story data" do
    assert %{
             relative_path: "docs/handbook/onboarding.md",
             filename: "onboarding.md",
             ext: ".md",
             kind: :markdown,
             content: content,
             rendered_html: rendered_html,
             file_size: 512,
             modified_at: @sample_mtime,
             raw_url: "/bo/files/docs/handbook/onboarding.md"
           } = FilePreviewFixtures.markdown()

    assert content =~ "# Onboarding"
    assert content =~ "**ZAQ**"
    assert rendered_html =~ "<strong>ZAQ</strong>"
    assert rendered_html =~ "<li>Item one</li>"
  end

  test "text fixture keeps markdown-looking content as plain text" do
    assert %{
             relative_path: "docs/readme.txt",
             filename: "readme.txt",
             ext: ".txt",
             kind: :text,
             content: content,
             rendered_html: nil,
             file_size: 1024,
             modified_at: @sample_mtime,
             raw_url: "/bo/files/docs/readme.txt"
           } = FilePreviewFixtures.text()

    assert String.starts_with?(content, "# Onboarding Guide")
    assert content =~ "## Step 1: Account setup"
  end

  test "image fixture contains an inline PNG payload" do
    assert %{
             relative_path: "assets/logo.png",
             filename: "logo.png",
             ext: ".png",
             kind: :image,
             content: nil,
             rendered_html: nil,
             file_size: 128,
             modified_at: @sample_mtime,
             raw_url: "data:image/png;base64," <> encoded
           } = FilePreviewFixtures.image()

    assert <<137, 80, 78, 71, 13, 10, 26, 10, _rest::binary>> = Base.decode64!(encoded)
  end

  test "pdf fixture contains an inline PDF payload" do
    assert %{
             relative_path: "reports/quarterly.pdf",
             filename: "quarterly.pdf",
             ext: ".pdf",
             kind: :pdf,
             content: nil,
             rendered_html: nil,
             file_size: 24_576,
             modified_at: @sample_mtime,
             raw_url: "data:application/pdf;base64," <> encoded
           } = FilePreviewFixtures.pdf()

    assert String.starts_with?(Base.decode64!(encoded), "%PDF-")
  end

  test "binary fixture exposes its sample download payload" do
    assert %{
             relative_path: "archive/data.xlsx",
             filename: "data.xlsx",
             ext: ".xlsx",
             kind: :binary,
             content: nil,
             rendered_html: nil,
             file_size: 4096,
             modified_at: @sample_mtime,
             raw_url: "data:application/octet-stream;base64," <> encoded
           } = FilePreviewFixtures.binary()

    assert Base.decode64!(encoded) == "ZAQ"
  end

  test "not-found fixture retains identity without preview metadata" do
    assert %{
             relative_path: "documents/missing-file.pdf",
             filename: "missing-file.pdf",
             ext: ".pdf",
             kind: :not_found,
             content: nil,
             rendered_html: nil,
             file_size: nil,
             modified_at: nil,
             raw_url: nil
           } = FilePreviewFixtures.not_found()
  end

  test "metadata-only fixture provides its standalone story input" do
    assert FilePreviewFixtures.meta_only_preview() == %{
             file_size: 24_576,
             modified_at: @sample_mtime
           }
  end
end
