# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.LoadStrategy.Inline do
  @moduledoc false
  # Selects each related query's rows as an array of `row(...)` records correlated to the parent
  # row, and decodes them back into what that query returns.

  require Ecto.Query

  @key :__ash_relationship_loads__

  def add(query, loads) do
    root_binding = query.__ash_bindings__.root_binding

    {selects, decoders} =
      Enum.reduce(loads, {%{}, %{}}, fn {name, relationship, data_layer_query},
                                        {selects, decoders} ->
        {inner, decoder} = select_as_row(data_layer_query)

        # Ecto gives a prefix-less subquery its parent's prefix; set the destination's, as a join
        # does.
        inner =
          Ecto.Query.from(row in inner,
            where:
              field(row, ^relationship.destination_attribute) ==
                field(parent_as(^root_binding), ^relationship.source_attribute)
          )
          |> AshSql.Join.set_join_prefix(query, relationship.destination)

        {Map.put(selects, name, Ecto.Query.dynamic(fragment("array(?)", subquery(inner)))),
         Map.put(decoders, name, decoder)}
      end)

    query =
      query
      |> Ecto.Query.select_merge(^%{__metadata__: %{@key => selects}})
      |> Map.update!(:__ash_bindings__, &Map.put(&1, :relationship_loads, decoders))

    {:ok, query}
  end

  # Decodes the rows `add/2` selected into what `run_query/2` returns for each related query.
  def decode_results(results, %{__ash_bindings__: %{relationship_loads: decoders}}, repo) do
    Enum.map(results, &decode_loads(&1, decoders, repo))
  end

  def decode_results(results, _query, _repo), do: results

  defp decode_loads(record, decoders, repo) do
    Map.update!(record, :__metadata__, fn metadata ->
      Map.update!(metadata, @key, fn loads ->
        Map.new(loads, fn {name, rows} ->
          {name, decode_rows(rows, Map.fetch!(decoders, name), repo)}
        end)
      end)
    end)
  end

  defp decode_rows(rows, %{layout: layout, query: query}, repo) do
    rows
    |> Enum.map(fn row ->
      {value, []} = decode(layout, Tuple.to_list(row), repo)
      value
    end)
    |> AshSql.Query.remap_mapped_fields(query)
  end

  defp decode({:source, schema, fields}, values, repo) do
    {own_values, rest} = Enum.split(values, length(fields))
    {repo.load(schema, {fields, own_values}), rest}
  end

  defp decode({:map, entries}, values, repo) do
    Enum.reduce(entries, {%{}, values}, fn {key, layout}, {map, values} ->
      {value, values} = decode(layout, values, repo)
      {Map.put(map, key, value), values}
    end)
  end

  defp decode({:merge, left, right}, values, repo) do
    {left, values} = decode(left, values, repo)
    {right, values} = decode(right, values, repo)
    # Shallow, as Ecto's select_merge is.
    {Map.merge(left, right), values}
  end

  defp decode({:value, nil}, [value | rest], _repo), do: {value, rest}

  defp decode({:value, type}, [value | rest], repo) do
    %{value: value} = repo.load(%{value: type}, {[:value], [value]})
    {value, rest}
  end

  defp decode({:subquery, nested}, [value | rest], repo) do
    {decode_rows(value, nested, repo), rest}
  end

  # The related query's select, as one `row(...)` of every value it selects in order, and how to
  # put those values back into the shape it selected.
  defp select_as_row(%{select: %Ecto.Query.SelectExpr{} = select} = query) do
    nested = query.__ash_bindings__[:relationship_loads] || %{}
    {layout, leaves} = layout(select.expr, select.take, query, [], nested)

    parts =
      leaves
      |> Enum.reverse()
      |> Enum.map(&{:expr, &1})
      |> Enum.intersperse({:raw, ", "})

    select = %{
      select
      | expr: {:fragment, [], [{:raw, "row("} | parts] ++ [{:raw, ")"}]},
        take: %{}
    }

    {%{query | select: select}, %{layout: layout, query: query}}
  end

  defp layout({:&, _, [ix]} = source, take, query, leaves, _nested) do
    schema = source_schema(query, ix)

    fields =
      case take do
        %{^ix => {_, fields}} -> fields
        _ -> schema.__schema__(:query_fields)
      end

    leaves =
      Enum.reduce(fields, leaves, fn field, leaves ->
        [{{:., [], [source, field]}, [], []} | leaves]
      end)

    # `load/2` takes each value under its column's name.
    {{:source, schema, Enum.map(fields, &schema.__schema__(:field_source, &1))}, leaves}
  end

  defp layout({:merge, _, [left, right]}, take, query, leaves, nested) do
    {left, leaves} = layout(left, take, query, leaves, nested)
    {right, leaves} = layout(right, take, query, leaves, nested)
    {{:merge, left, right}, leaves}
  end

  defp layout({:%{}, _, entries}, take, query, leaves, nested) do
    {entries, leaves} =
      Enum.map_reduce(entries, leaves, fn
        {@key, {:%{}, _, loads}}, leaves ->
          {loads, leaves} =
            Enum.map_reduce(loads, leaves, fn {name, expr}, leaves ->
              {{name, {:subquery, Map.fetch!(nested, name)}}, [expr | leaves]}
            end)

          {{@key, {:map, loads}}, leaves}

        {key, value}, leaves ->
          {layout, leaves} = layout(value, take, query, leaves, nested)
          {{key, layout}, leaves}
      end)

    {{:map, entries}, leaves}
  end

  defp layout({:type, _, [_expr, type]} = expr, _take, _query, leaves, _nested) do
    {{:value, type}, [expr | leaves]}
  end

  defp layout(expr, _take, _query, leaves, _nested) do
    {{:value, nil}, [expr | leaves]}
  end

  defp source_schema(query, 0), do: elem(query.from.source, 1)
  defp source_schema(query, ix), do: elem(Enum.at(query.joins, ix - 1).source, 1)
end
