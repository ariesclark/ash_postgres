defmodule AshPostgres.HolesTest do
  use AshPostgres.RepoCase, async: false

  alias AshPostgres.Test.{Author, Post}
  import Ash.Expr

  test "a filter on the actor and an argument plans once, and runs with each request's values" do
    filter =
      Ash.Expr.fill_template(
        expr(author_id == ^actor(:id) and title == ^arg(:title)),
        holes: true
      )

    {:ok, data_layer_query} =
      Post
      |> Ash.Query.new()
      |> Ash.Query.do_filter(filter)
      |> Ash.Query.select([:id])
      |> Ash.Query.data_layer_query()

    {sql, params} = AshPostgres.TestRepo.to_sql(:all, data_layer_query)

    assert [
             %Ecto.Query.Param{name: {:actor, [:id]}},
             %Ecto.Query.Param{name: {:arg, :title}},
             "sponsored"
           ] = params

    alice = Ash.create!(Author, %{first_name: "alice"})
    bob = Ash.create!(Author, %{first_name: "bob"})
    hello = Ash.create!(Post, %{title: "hello", author_id: alice.id})
    Ash.create!(Post, %{title: "bye", author_id: alice.id})
    Ash.create!(Post, %{title: "hello", author_id: bob.id})

    run = fn actor, args ->
      inputs = %{{:actor, [:id]} => actor.id, {:arg, :title} => args.title}

      values =
        Enum.map(params, fn
          %Ecto.Query.Param{name: name} = param ->
            {:ok, dumped} =
              Ecto.Query.Param.cast_and_dump(param, inputs[name], Ecto.Adapters.Postgres)

            dumped

          constant ->
            constant
        end)

      %{rows: rows} = AshPostgres.TestRepo.query!(sql, values)
      Enum.map(rows, fn [id] -> Ecto.UUID.cast!(id) end)
    end

    assert run.(alice, %{title: "hello"}) == [hello.id]
    assert run.(bob, %{title: "bye"}) == []
  end
end
