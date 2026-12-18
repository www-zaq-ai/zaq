defmodule Zaq.Channels.EmailBridge.ImapAdapter.ThreadingTest do
  use ExUnit.Case, async: true

  alias Zaq.Channels.EmailBridge.ImapAdapter.Threading

  test "prefers in_reply_to over other headers" do
    headers = %{
      "in_reply_to" => "<parent@example.com>",
      "references" => "<first@example.com> <second@example.com>",
      "message_id" => "<self@example.com>"
    }

    assert Threading.resolve_thread_id(headers) == "parent@example.com"
  end

  test "falls back to the last references message id" do
    headers = %{
      "references" => "<first@example.com> <second@example.com>",
      "message_id" => "<self@example.com>"
    }

    assert Threading.resolve_thread_id(headers) == "second@example.com"
  end

  test "falls back to message_id" do
    headers = %{"message_id" => "<self@example.com>"}

    assert Threading.resolve_thread_id(headers) == "self@example.com"
  end

  test "resolve_thread_key prefers first references message id" do
    headers = %{
      "in_reply_to" => "<parent@example.com>",
      "references" => "<root@example.com> <parent@example.com>",
      "message_id" => "<self@example.com>"
    }

    assert Threading.resolve_thread_key(headers) == "root@example.com"
  end

  test "resolve_thread_key falls back to in_reply_to then message_id" do
    assert Threading.resolve_thread_key(%{"in_reply_to" => "<parent@example.com>"}) ==
             "parent@example.com"

    assert Threading.resolve_thread_key(%{"message_id" => "<self@example.com>"}) ==
             "self@example.com"
  end

  test "references parsing accepts linear whitespace separators" do
    headers = %{"references" => "<first@example.com>\t<second@example.com>"}

    assert Threading.resolve_thread_key(headers) == "first@example.com"
    assert Threading.resolve_thread_id(headers) == "second@example.com"
  end

  test "non-map input has no thread identity" do
    assert Threading.resolve_thread_key(nil) == nil
    assert Threading.resolve_thread_id(nil) == nil
  end

  test "a references list uses its first and last usable IDs" do
    headers = %{
      "references" => [
        nil,
        "<>",
        "  <root@example.com>\t",
        :ignored,
        "<parent@example.com>",
        " \t ",
        42
      ],
      "message_id" => "<self@example.com>"
    }

    assert Threading.resolve_thread_key(headers) == "root@example.com"
    assert Threading.resolve_thread_id(headers) == "parent@example.com"
  end

  test "an unsupported references value falls back to the current message" do
    headers = %{"references" => 42, "message_id" => "<self@example.com>"}

    assert Threading.resolve_thread_key(headers) == "self@example.com"
    assert Threading.resolve_thread_id(headers) == "self@example.com"
  end

  test "an unusable references list falls back to the current message" do
    headers = %{
      "references" => [nil, "<>", " \t ", :ignored],
      "message_id" => "<self@example.com>"
    }

    assert Threading.resolve_thread_key(headers) == "self@example.com"
    assert Threading.resolve_thread_id(headers) == "self@example.com"
  end

  use ExUnitProperties

  property "references preserve root and closest parent around unusable entries" do
    check all(
            root_local <- string(:alphanumeric, min_length: 1, max_length: 12),
            parent_local <- string(:alphanumeric, min_length: 1, max_length: 12),
            middle_locals <-
              list_of(string(:alphanumeric, min_length: 1, max_length: 12), max_length: 5),
            leading_junk <- member_of([nil, :ignored, "<>", " \t "]),
            trailing_junk <- member_of([nil, :ignored, "<>", " \t "])
          ) do
      root = "root-#{root_local}@example.com"
      parent = "parent-#{parent_local}@example.com"

      references =
        [leading_junk, "<#{root}>"] ++
          Enum.map(middle_locals, &"<middle-#{&1}@example.com>") ++
          ["<#{parent}>", trailing_junk]

      headers = %{"references" => references}
      assert Threading.resolve_thread_key(headers) == root
      assert Threading.resolve_thread_id(headers) == parent
    end
  end
end
