# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.Test.LoadStrategyTest do
  use AshPostgres.RepoCase, async: false

  require Ash.Query

  alias AshPostgres.MultitenancyTest.Org
  alias AshPostgres.MultitenancyTest.Post, as: TenantPost
  alias AshPostgres.Test.{Comment, Post}

  # The test repos' default load strategy.
  setup do
    previous = Application.fetch_env(:ash_postgres, :test_load_strategy)
    Application.put_env(:ash_postgres, :test_load_strategy, :inline)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ash_postgres, :test_load_strategy, value)
        :error -> Application.delete_env(:ash_postgres, :test_load_strategy)
      end
    end)
  end

  @calculations_and_aggregates [
    :upper_title,
    :title_twice_with_calc,
    :count_of_comments,
    :first_comment,
    :comment_ids,
    :latest_comment_created_at
  ]

  # The SQL sent through either test repo while `fun` runs in this process.
  defp queries(fun) do
    me = self()
    handler = "load-strategy-#{System.unique_integer()}"

    :telemetry.attach_many(
      handler,
      [[:ash_postgres, :test_repo, :query], [:ash_postgres, :test_no_sandbox_repo, :query]],
      fn _, _, %{query: query}, _ -> if self() == me, do: send(me, {:query, query}) end,
      nil
    )

    try do
      result = fun.()
      {result, receive_all(:query)}
    after
      :telemetry.detach(handler)
    end
  end

  defp receive_all(tag) do
    receive do
      {^tag, value} -> [value | receive_all(tag)]
    after
      0 -> []
    end
  end

  defp read_with(strategy, fun) do
    Application.put_env(:ash_postgres, :test_load_strategy, strategy)
    fun.()
  after
    Application.put_env(:ash_postgres, :test_load_strategy, :inline)
  end

  defp create_post(title) do
    Post |> Ash.Changeset.for_create(:create, %{title: title}) |> Ash.create!()
  end

  defp create_comment(post, attrs) do
    Comment
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :post_id, post.id))
    |> Ash.create!()
  end

  test "values of Postgres enum, composite and citext types in a loaded record load as their Ash types" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{
        title: "typed",
        status_enum: :open,
        composite_point: %{x: 1, y: 2},
        category: "MiXeD"
      })
      |> Ash.create!()

    create_comment(post, %{title: "comment"})

    read = fn ->
      Comment
      |> Ash.Query.load(post: [:status_enum, :composite_point, :category])
      |> Ash.read_one!()
      |> Map.fetch!(:post)
      |> Map.take([:status_enum, :composite_point, :category])
    end

    {loaded, sql} = queries(read)

    assert [_one_query] = sql
    assert loaded == read_with(:separate, read)
    assert %{status_enum: :open, composite_point: %{x: 1, y: 2}} = loaded
    assert to_string(loaded.category) == "MiXeD"
  end

  test "a related read that fails while being built returns its error" do
    Org |> Ash.Changeset.for_create(:create, %{name: "no tenant"}) |> Ash.create!()

    for strategy <- [:separate, :inline] do
      assert {:error, %Ash.Error.Invalid{} = error} =
               read_with(strategy, fn -> Org |> Ash.Query.load(:posts) |> Ash.read() end),
             "#{strategy}"

      assert Exception.message(error) =~ "require a tenant", "#{strategy}"
    end
  end

  test "a global related resource loads from its own schema, not the tenant's" do
    org = Org |> Ash.Changeset.for_create(:create, %{name: "global"}) |> Ash.create!()
    tenant = "org_#{org.id}"

    TenantPost
    |> Ash.Changeset.for_create(:create, %{name: "in tenant", org_id: org.id}, tenant: tenant)
    |> Ash.create!()

    {loaded, sql} =
      queries(fn ->
        TenantPost |> Ash.Query.load(:org) |> Ash.read_one!(tenant: tenant)
      end)

    assert [_one_query] = sql
    assert loaded.org.id == org.id
  end

  test "a related resource in the tenant's schema loads from that schema" do
    org = Org |> Ash.Changeset.for_create(:create, %{name: "inline loads"}) |> Ash.create!()
    tenant = "org_#{org.id}"

    post =
      TenantPost
      |> Ash.Changeset.for_create(:create, %{name: "in tenant"}, tenant: tenant)
      |> Ash.create!()

    {loaded, sql} =
      queries(fn ->
        TenantPost
        |> Ash.Query.load(:self)
        |> Ash.read_one!(tenant: tenant)
      end)

    assert [_one_query] = sql
    assert loaded.self.id == post.id
  end

  test "the related read's policy filter applies to its rows" do
    post = create_post("post")
    for title <- ["yes", "no"], do: create_comment(post, %{title: title})

    actor = %{titles: ["yes"]}

    read = fn ->
      Post
      |> Ash.Query.for_read(:allow_any)
      |> Ash.Query.load(comments: Ash.Query.for_read(Comment, :read_in_titles, %{}, actor: actor))
      |> Ash.read_one!(actor: actor, authorize?: true)
      |> Map.fetch!(:comments)
      |> Enum.map(& &1.title)
    end

    {titles, sql} = queries(read)

    assert [_one_query] = sql
    assert titles == ["yes"]
  end

  test "related rows keep the relationship's sort" do
    post = create_post("post")
    for likes <- [2, 9, 5], do: create_comment(post, %{title: "#{likes}", likes: likes})

    {likes, sql} =
      queries(fn ->
        Post
        |> Ash.Query.load(:comments_sorted_by_likes)
        |> Ash.read_one!()
        |> Map.fetch!(:comments_sorted_by_likes)
        |> Enum.map(& &1.likes)
      end)

    assert [_one_query] = sql
    assert likes == [9, 5, 2]
  end

  test "records that share a belongs_to parent each load it" do
    first = create_post("first")
    second = create_post("second")
    for title <- ["a", "b"], do: create_comment(first, %{title: title})
    create_comment(second, %{title: "c"})

    {posts, sql} =
      queries(fn ->
        Comment
        |> Ash.Query.sort(:title)
        |> Ash.Query.load(:post)
        |> Ash.read!()
        |> Enum.map(&{&1.title, &1.post.title})
      end)

    assert [_one_query] = sql
    assert posts == [{"a", "first"}, {"b", "first"}, {"c", "second"}]
  end

  test "nested loads correlate to their own parent rows at every level" do
    for title <- ["first", "second"] do
      post = create_post(title)
      for n <- [1, 2], do: create_comment(post, %{title: "#{title} #{n}"})
    end

    {loaded, sql} =
      queries(fn ->
        Post
        |> Ash.Query.sort(:title)
        |> Ash.Query.load(comments: [post: :comments])
        |> Ash.read!()
        |> Enum.map(fn post ->
          {post.title,
           post.comments
           |> Enum.map(
             &{&1.title, &1.post.title,
              &1.post.comments |> Enum.map(fn c -> c.title end) |> Enum.sort()}
           )
           |> Enum.sort()}
        end)
      end)

    assert [_one_query] = sql

    assert loaded == [
             {"first",
              [
                {"first 1", "first", ["first 1", "first 2"]},
                {"first 2", "first", ["first 1", "first 2"]}
              ]},
             {"second",
              [
                {"second 1", "second", ["second 1", "second 2"]},
                {"second 2", "second", ["second 1", "second 2"]}
              ]}
           ]
  end

  test "calculations and aggregates load on related records" do
    post = create_post("post")
    [a, b] = for title <- ["a", "b"], do: create_comment(post, %{title: title})

    read = fn ->
      Comment
      |> Ash.Query.filter(title == "a")
      |> Ash.Query.load(post: @calculations_and_aggregates)
      |> Ash.read_one!()
      |> Map.fetch!(:post)
      |> Map.take(@calculations_and_aggregates)
    end

    {loaded, sql} = queries(read)

    assert [_one_query] = sql

    assert %{loaded | comment_ids: Enum.sort(loaded.comment_ids)} == %{
             upper_title: "POST",
             title_twice_with_calc: "in expr:postpost",
             count_of_comments: 2,
             first_comment: "a",
             comment_ids: Enum.sort([a.id, b.id]),
             latest_comment_created_at: Enum.max([a.created_at, b.created_at], DateTime)
           }
  end

  test "a related read's select and runtime-cast types apply to its rows" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "post", status_enum_no_cast: :open, score: 1})
      |> Ash.create!()

    create_comment(post, %{title: "comment"})

    read = fn ->
      Comment
      |> Ash.Query.load(post: Ash.Query.select(Post, [:title, :status_enum_no_cast]))
      |> Ash.read_one!()
      |> Map.fetch!(:post)
    end

    {loaded, sql} = queries(read)

    assert [_one_query] = sql
    assert loaded == read_with(:separate, read)
    assert %{title: "post", status_enum_no_cast: :open, score: %Ash.NotLoaded{}} = loaded
  end

  test "a load added or removed by the parent's before action hook behaves as it would separately" do
    create_post("post") |> create_comment(%{title: "comment"})

    for {name, query} <- [
          adds: Ash.Query.for_read(Post, :loads_comments_in_before_action),
          removes:
            Post
            |> Ash.Query.for_read(:unloads_comments_in_before_action)
            |> Ash.Query.load(:comments)
        ] do
      read = fn ->
        case Ash.read_one!(query).comments do
          %Ash.NotLoaded{} -> :not_loaded
          comments -> Enum.map(comments, & &1.title)
        end
      end

      assert {name, read_with(:inline, read)} == {name, read_with(:separate, read)}
    end
  end

  test "a load whose preparation adds a before action hook is prepared once and loads separately" do
    post = create_post("post")
    for title <- ["b", "a"], do: create_comment(post, %{title: title})

    for strategy <- [:inline, :separate] do
      {titles, sql} =
        read_with(strategy, fn ->
          queries(fn ->
            Post
            |> Ash.Query.load(:comments_read_with_before_action)
            |> Ash.read_one!()
            |> Map.fetch!(:comments_read_with_before_action)
            |> Enum.map(& &1.title)
          end)
        end)

      assert {strategy, titles, length(sql), receive_all(:prepared)} ==
               {strategy, ["a", "b"], 2, [:read_with_before_action]}
    end
  end

  test "a related read's after action error comes back from the read" do
    post = create_post("post")
    create_comment(post, %{title: "comment"})

    failing = Ash.Query.after_action(Comment, fn _query, _comments -> {:error, "boom"} end)

    for strategy <- [:inline, :separate] do
      assert {:error, error} =
               read_with(strategy, fn ->
                 Post |> Ash.Query.load(comments: failing) |> Ash.read()
               end),
             "#{strategy}"

      assert Exception.message(error) =~ "boom", "#{strategy}"
    end
  end

  test "each page of a paginated read takes its loads in its own query" do
    for title <- ["a", "b"], do: create_post(title) |> create_comment(%{title: "on #{title}"})

    {pages, sql} =
      queries(fn ->
        page =
          Post
          |> Ash.Query.sort(:title)
          |> Ash.Query.load(:comments)
          |> Ash.read!(action: :paginated, page: [limit: 1])

        next = Ash.page!(page, :next)
        Enum.map([page, next], fn page -> Enum.map(page.results, &hd(&1.comments).title) end)
      end)

    assert pages == [["on a"], ["on b"]]
    assert [_first_page, _next_page] = sql
  end

  test "loads of a distinct, combination or modify_query read load separately" do
    for title <- ["a", "a", "b"],
        do: create_post(title) |> create_comment(%{title: "on #{title}"})

    for {name, query} <- [
          distinct: Ash.Query.distinct(Post, :title),
          distinct_in_before_action: Ash.Query.for_read(Post, :distinct_in_before_action),
          combination: Ash.Query.for_read(Post, :first_and_last_post),
          modify_query: Ash.Query.for_read(Post, :with_modify_query)
        ] do
      read = fn ->
        query
        |> Ash.Query.load(:comments)
        |> Ash.read!()
        |> Enum.map(&{&1.title, Enum.map(&1.comments, fn comment -> comment.title end)})
        |> Enum.sort()
      end

      {loaded, sql} = queries(read)

      assert {name, loaded} == {name, read_with(:separate, read)}
      assert {name, length(sql)} == {name, 2}
    end
  end

  test "a relationship with parent/1 in its filter loads separately" do
    post = create_post("match")
    for title <- ["match", "other"], do: create_comment(post, %{title: title})

    {titles, sql} =
      queries(fn ->
        Post
        |> Ash.Query.load(:comments_titled_like_post)
        |> Ash.read_one!()
        |> Map.fetch!(:comments_titled_like_post)
        |> Enum.map(& &1.title)
      end)

    assert titles == ["match"]
    assert [_post, _comments] = sql
  end

  test "a manual relationship loads through its own implementation" do
    post = create_post("match")
    for title <- ["a match", "other"], do: create_comment(post, %{title: title})

    {titles, sql} =
      queries(fn ->
        Post
        |> Ash.Query.load(:comments_containing_title)
        |> Ash.read_one!()
        |> Map.fetch!(:comments_containing_title)
        |> Enum.map(& &1.title)
      end)

    assert titles == ["a match"]
    assert [_post, _comments] = sql
  end

  test "field policies hide forbidden fields on loaded records" do
    alias AshPostgres.Test.ProjectTickets.{Project, Ticket}

    Ash.create!(Project, %{id: 1})

    for {id, owner_id} <- [{1, 1}, {2, 2}] do
      Ash.create!(Ticket, %{id: id, hours: id * 10, owner_id: owner_id, project_id: 1},
        authorize?: false
      )
    end

    read = fn ->
      Project
      |> Ash.Query.load(tickets: Ash.Query.sort(Ticket, :id))
      |> Ash.read_one!(actor: %{id: 1}, authorize?: true)
      |> Map.fetch!(:tickets)
      |> Enum.map(& &1.hours)
    end

    {hours, sql} = queries(read)

    assert [10, %Ash.ForbiddenField{field: :hours}] = hours
    assert hours == read_with(:separate, read)
    assert [_one_query] = sql
  end

  test "Ash.data_layer_query/2 leaves loads to the caller" do
    post = create_post("post")
    create_comment(post, %{title: "comment"})

    {:ok, %{query: query, run: run, load: load, ash_query: ash_query}} =
      Post |> Ash.Query.load(:comments) |> Ash.data_layer_query()

    refute inspect(query) =~ "array("
    assert {:ok, [loaded]} = run.(query)
    assert {:ok, [%{comments: [%{title: "comment"}]}]} = load.(ash_query, [loaded])
  end

  test "a parent read that bypasses multitenancy loads tenant-scoped records of every tenant" do
    post = create_post("post")
    other = create_post("other")

    for org_id <- [Ash.UUID.generate(), Ash.UUID.generate()] do
      AshPostgres.MultitenancyTest.TenantPostLink
      |> Ash.Changeset.for_create(:create, %{source_id: post.id, dest_id: other.id},
        tenant: org_id
      )
      |> Ash.Changeset.force_change_attribute(:org_id, org_id)
      |> Ash.create!()
    end

    for strategy <- [:inline, :separate] do
      loaded =
        read_with(strategy, fn ->
          Post
          |> Ash.Query.for_read(:bypass_all_read)
          |> Ash.Query.filter(id == ^post.id)
          |> Ash.Query.load(:tenant_links)
          |> Ash.read_one()
        end)

      assert {_strategy, {:ok, %{tenant_links: [_, _]}}} = {strategy, loaded}
    end
  end

  test "a related read built for an inline load leaves no process running" do
    post = create_post("post")
    create_comment(post, %{title: "comment"})

    links = fn -> self() |> Process.info(:links) |> elem(1) |> MapSet.new() end
    before = links.()

    Post |> Ash.Query.load(comments: [:post, :ratings]) |> Ash.read_one!()

    assert MapSet.difference(links.(), before) == MapSet.new()
  end

  test "a read's load_strategy option overrides the repo's default at every level" do
    post = create_post("post")
    create_comment(post, %{title: "comment"})

    for {default, strategy, query_count} <- [
          {:inline, :separate, 3},
          {:separate, :inline, 1}
        ] do
      {loaded, sql} =
        read_with(default, fn ->
          queries(fn ->
            Post
            |> Ash.Query.load(comments: :post)
            |> Ash.read_one!(load_strategy: strategy)
          end)
        end)

      assert [%{title: "comment", post: %{title: "post"}}] = loaded.comments
      assert {default, strategy, length(sql)} == {default, strategy, query_count}
    end
  end

  test "a load the data layer left out of a result loads separately" do
    post = create_post("post")
    create_comment(post, %{title: "comment"})

    drop_comments = fn _query, posts ->
      {:ok,
       Enum.map(posts, fn post ->
         update_in(post.__metadata__, fn metadata ->
           case metadata do
             %{__ash_relationship_loads__: loads} ->
               %{metadata | __ash_relationship_loads__: Map.delete(loads, :comments)}

             metadata ->
               metadata
           end
         end)
       end)}
    end

    {loaded, sql} =
      queries(fn ->
        Post
        |> Ash.Query.after_action(drop_comments)
        |> Ash.Query.load([:comments, :comments_sorted_by_likes])
        |> Ash.read_one!()
      end)

    assert [%{title: "comment"}] = loaded.comments
    assert [_post, _comments] = sql
  end

  test "a nested load that can't be inline loads separately under one that is" do
    post = create_post("post")
    linked = create_post("linked")
    create_comment(post, %{title: "comment"})

    post
    |> Ash.Changeset.new()
    |> Ash.Changeset.manage_relationship(:linked_posts, [linked], type: :append_and_remove)
    |> Ash.update!()

    {loaded, sql} =
      queries(fn ->
        Comment
        |> Ash.Query.load(post: :linked_posts)
        |> Ash.read_one!()
      end)

    assert [%{title: "linked"}] = loaded.post.linked_posts
    assert [_comments_with_posts, _linked_posts] = sql
  end

  defmodule Notifier do
    @moduledoc false
    use Ash.Notifier

    def notify(%{metadata: %{test_pid: pid}} = notification),
      do: send(pid, {:notified, notification.data})
  end

  test "a related read's after action notifications are sent" do
    post = create_post("post")
    create_comment(post, %{title: "comment"})
    me = self()

    notifying =
      Ash.Query.after_action(Comment, fn query, comments ->
        notification = %Ash.Notifier.Notification{
          resource: Comment,
          for: [Notifier],
          data: Enum.map(comments, & &1.title),
          metadata: %{test_pid: me},
          action: query.action
        }

        {:ok, comments, [notification]}
      end)

    for strategy <- [:inline, :separate] do
      read_with(strategy, fn ->
        Post |> Ash.Query.load(comments: notifying) |> Ash.read_one!()
      end)

      assert {strategy, receive_all(:notified)} == {strategy, [["comment"]]}
    end
  end

  test "a has_one loads its record, or nil without one" do
    author =
      AshPostgres.Test.Author
      |> Ash.Changeset.for_create(:create, %{first_name: "a"})
      |> Ash.create!()

    AshPostgres.Test.Profile
    |> Ash.Changeset.for_create(:create, %{description: "profile", author_id: author.id})
    |> Ash.create!()

    AshPostgres.Test.Author
    |> Ash.Changeset.for_create(:create, %{first_name: "b"})
    |> Ash.create!()

    {loaded, sql} =
      queries(fn ->
        AshPostgres.Test.Author
        |> Ash.Query.sort(:first_name)
        |> Ash.Query.load(:profile)
        |> Ash.read!()
        |> Enum.map(&{&1.first_name, &1.profile && &1.profile.description})
      end)

    assert [_one_query] = sql
    assert loaded == [{"a", "profile"}, {"b", nil}]
  end

  test "a related read's after action hooks run once, on its rows, and not without parent rows" do
    post = create_post("post")
    for title <- ["a", "b"], do: create_comment(post, %{title: title})

    read = fn title ->
      me = self()

      comments =
        Ash.Query.after_action(Comment, fn _query, comments ->
          send(me, {:after_action, comments |> Enum.map(& &1.title) |> Enum.sort()})
          {:ok, comments}
        end)

      Post
      |> Ash.Query.filter(title == ^title)
      |> Ash.Query.load(comments: comments)
      |> Ash.read!()

      receive_all(:after_action)
    end

    for strategy <- [:inline, :separate] do
      assert read_with(strategy, fn -> read.("post") end) == [["a", "b"]],
             "#{strategy}"

      assert read_with(strategy, fn -> read.("none") end) == [], "#{strategy}"
    end
  end

  test "a related read with a before action hook or a lock loads separately" do
    post = create_post("post")
    create_comment(post, %{title: "comment"})
    me = self()

    with_hook =
      Ash.Query.before_action(Comment, fn query ->
        send(me, :before_action)
        query
      end)

    for comments <- [with_hook, Ash.Query.lock(Comment, "FOR UPDATE")] do
      {loaded, sql} =
        queries(fn ->
          AshPostgres.TestRepo.transaction(fn ->
            Post |> Ash.Query.load(comments: comments) |> Ash.read_one!()
          end)
        end)

      assert {:ok, %{comments: [%{title: "comment"}]}} = loaded
      assert ["begin", _post, _comments, "commit"] = sql
    end

    assert_received :before_action
    refute_received :before_action
  end

  test "a related read whose result is already set returns that result, not the table's rows" do
    post = create_post("post")
    create_comment(post, %{title: "from the table"})
    set = %Comment{id: Ash.UUID.generate(), post_id: post.id, title: "set by the read"}

    for strategy <- [:inline, :separate] do
      comments =
        read_with(strategy, fn ->
          Post
          |> Ash.Query.load(comments: Ash.Query.set_result(Comment, {:ok, [set]}))
          |> Ash.read_one!()
          |> Map.fetch!(:comments)
          |> Enum.map(& &1.title)
        end)

      assert {strategy, comments} == {strategy, ["set by the read"]}
    end
  end

  test "a relationship limit, a transaction or authorize_read_with :error loads separately" do
    create_post("post") |> create_comment(%{title: "comment"})

    for relationship <- [
          :first_comment_by_title,
          :comments_read_in_transaction,
          :comments_erroring_when_forbidden
        ] do
      read = fn ->
        Post
        |> Ash.Query.load(relationship)
        |> Ash.read_one!()
        |> Map.fetch!(relationship)
        |> Enum.map(& &1.title)
      end

      {loaded, sql} = queries(read)

      assert {relationship, loaded} == {relationship, ["comment"]}
      assert {relationship, loaded} == {relationship, read_with(:separate, read)}

      assert {relationship, length(Enum.reject(sql, &(&1 in ["begin", "commit"])))} ==
               {relationship, 2}
    end
  end

  test "a load the data layer can't inline loads separately beside one it can" do
    post = create_post("post")
    linked = create_post("linked")
    create_comment(post, %{title: "comment"})

    post
    |> Ash.Changeset.new()
    |> Ash.Changeset.manage_relationship(:linked_posts, [linked], type: :append_and_remove)
    |> Ash.update!()

    read = fn ->
      Post
      |> Ash.Query.filter(id == ^post.id)
      |> Ash.Query.load([:comments, :linked_posts])
      |> Ash.read_one!()
      |> then(
        &{Enum.map(&1.comments, fn c -> c.title end),
         Enum.map(&1.linked_posts, fn p -> p.title end)}
      )
    end

    {loaded, inline_sql} = queries(read)

    assert loaded == {["comment"], ["linked"]}
    assert [_with_comments, _linked_posts] = inline_sql
  end

  test "a locked read takes its loads in the same query" do
    post = create_post("locked")
    create_comment(post, %{title: "loaded"})

    {{:ok, loaded}, sql} =
      queries(fn ->
        AshPostgres.TestRepo.transaction(fn ->
          Post |> Ash.Query.lock("FOR UPDATE") |> Ash.Query.load(:comments) |> Ash.read_one!()
        end)
      end)

    assert [%{title: "loaded"}] = loaded.comments
    assert ["begin", locked, "commit"] = sql
    assert [_, after_comments] = String.split(locked, ~s|"comments"|, parts: 2)
    assert after_comments =~ "FOR UPDATE"
  end
end
