defmodule Zaq.RepoTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts.Role
  alias Zaq.Repo

  test "all_by_id/2 selects the requested ID within its query" do
    selected = role_fixture()
    other = role_fixture()
    role_ids = [selected.id, other.id]

    query = from role in Role, where: role.id in ^role_ids

    assert Repo.all_by_id(query, id: selected.id, after_id: selected.id, limit: 0) == [
             selected
           ]

    excluding_query = from role in query, where: role.id == ^other.id
    assert Repo.all_by_id(excluding_query, id: selected.id) == []
  end
end
