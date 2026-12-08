<!--
SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>

SPDX-License-Identifier: MIT
-->

# Load Strategies

With Ash's `:inline` load strategy, AshPostgres selects relationship loads
inline with their parent rows, in the read's own query, so a read with loads
can take one round trip. Make it the default for every read through a repo:

```elixir
defmodule MyApp.Repo do
  use AshPostgres.Repo, otp_app: :my_app

  def default_load_strategy, do: :inline
end
```

or choose it for one read, either way, with Ash's `load_strategy` option:

```elixir
Ash.read!(query, load_strategy: :inline)
```

Each related read selects its rows as an array of records, correlated to the
parent row, with the filters, policies and sort it would have on its own. See
[Ash's relationships guide](https://hexdocs.pm/ash/relationships.html#load-strategies)
for what that costs and which loads Ash runs separately. A locked read locks only
the main query's rows, as it does when relationships load separately.

Loads run on the main query's repo, so a repo set in its context
(`context: %{data_layer: %{repo: ...}}`) serves its loads too, and they see its
transaction. Relationships that load separately use their destination's own
repo.

These load separately:

- `many_to_many` relationships
- relationships to a polymorphic resource, or to a resource in another repo
