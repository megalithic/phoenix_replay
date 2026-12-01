# Storage

In-progress sessions live in memory. When a session ends, it is saved through the configured storage backend, a `{module, opts}` tuple.

## Files

The default backend writes each recording as a compressed Erlang term file, plus a small summary file so listings never decode recordings:

```elixir
config :phoenix_replay,
  storage: {PhoenixReplay.Storage.File, path: "/var/lib/my_app/replays"}
```

The default `:path` is `"priv/replay_recordings"`, relative to the working directory. In a release, point it at a writable directory.

Summaries are kept in memory once read, so the dashboard's list reads only the summary files it has not seen. Files other nodes write to a shared directory still show up: each list compares the index with the directory.

## Ecto

Store recordings in a table through your repo. The backend is tested on:

| Database | Adapter |
| --- | --- |
| PostgreSQL | `Ecto.Adapters.Postgres` (Postgrex) |
| SQLite | `Ecto.Adapters.SQLite3` (ecto_sqlite3) |
| DuckDB | `Ecto.Adapters.QuackDB` ([QuackDB](https://hexdocs.pm/quackdb)) |

MySQL is not supported: saving a recording upserts it on its `id`, and Ecto cannot name the conflict target on MySQL.

```elixir
config :phoenix_replay, storage: {PhoenixReplay.Storage.Ecto, repo: MyApp.Repo}
```

Create the table with a migration that calls `PhoenixReplay.Storage.Ecto.Migration`:

```elixir
defmodule MyApp.Repo.Migrations.AddPhoenixReplay do
  use Ecto.Migration

  def up, do: PhoenixReplay.Storage.Ecto.Migration.up(version: 3)
  def down, do: PhoenixReplay.Storage.Ecto.Migration.down(version: 3)
end
```

The table is versioned, and pinning the version keeps the migration doing the same thing after later releases. When a release changes the table, the changelog says so; add a migration that upgrades from the version you have, such as `up(from: 2, version: 3)` for a table PhoenixReplay 0.5 created. Version 3 adds the columns the recording list filters where a visit came from, its device type and browser by, and a `phoenix_replay_marks` table for [marks](telemetry-and-logs.md#marking-moments); it fills the new columns of rows saved earlier, except their browser.

The dashboard reads one page at a time in SQL, with a count for the total. Event names are stored encoded, so text search, which also matches event names, and filtering by an event name check the rows that match the other filters after reading them. The names the filter suggests come from the 500 most recent recordings.

## Clusters

Connect your BEAM nodes, for example with libcluster, and configure them to share storage: the same database with `PhoenixReplay.Storage.Ecto`, or a shared directory with file storage. A shared database alone does not connect nodes.

Running sessions stay in the memory of the node recording them. The dashboard queries connected nodes for **Live now**, filter values and activity counts, and opens a running session through the node holding its buffer. It uses that session's redactor and any chunks already flushed to storage; authorization is still checked on the node serving the viewer. Saved recordings are read from shared storage as usual.

Discovery waits up to one second for connected nodes and ignores failures and timeouts, so an unavailable node does not hide sessions on healthy nodes. Discovery work is also bounded on the owning node, rather than left running after the lookup times out. Opening a session waits for its owning node to finish redaction, without a time limit, but stops that work if the viewer's loading task exits or disconnects. If the owning node disconnects or its read fails, the dashboard falls back to storage; an unsaved session on it is unavailable until it reconnects. Nodes should run the same application and PhoenixReplay code, since live playback calls code across nodes and renders the application's templates.

## Running sessions

A running session is buffered in memory. With file storage, PhoenixReplay also writes it to disk in chunks while it runs, so its events leave memory however long it lasts, and a crash of the node loses at most the last few seconds:

```elixir
config :phoenix_replay,
  flush: [events: 200, interval: 5_000]
```

A chunk is written once a session has buffered `:events` events, or `:interval` milliseconds after its last one. Only sessions that will be kept are written, as `:keep` decides from the events seen so far; see [Telemetry and Logs](telemetry-and-logs.md#keeping-the-sessions-that-matter). Each chunk is redacted before it is written, so opening a running session in the dashboard only redacts the events since its last chunk. `flush: false` keeps sessions in memory until they end. `:flush` can be set per live session too.

Chunks are appended to `<id>.<node>.part` as checksummed frames. When the session ends, its chunks and remaining events are saved as one compressed recording, written to a temporary file, synced and renamed into place, and the part file is deleted. If the node stops first, the next start saves what was written as a recording ending in an `:exit` event that says it was interrupted. Nodes sharing a directory only recover their own part files.

A plain write survives a crash of the BEAM. To also survive losing power or the operating system, sync each chunk, at a cost per chunk:

```elixir
config :phoenix_replay,
  storage: {PhoenixReplay.Storage.File, path: "priv/replay_recordings", sync: true}
```

`PhoenixReplay.Storage.Ecto` saves each recording once, when it ends. A custom backend can take chunks by implementing the optional callbacks of `PhoenixReplay.Storage`.

When the application stops, it waits for recordings being saved or written.

## Retention

`PhoenixReplay.Storage.Retention` deletes stored recordings older than `:max_age` milliseconds or beyond the newest `:max_count`, every `:interval` milliseconds:

```elixir
config :phoenix_replay,
  retention: [max_age: :timer.hours(24 * 7), max_count: 1_000, interval: :timer.minutes(10)]
```

Without `:max_age` or `:max_count`, recordings are kept until deleted from the dashboard.

## Format

Recordings are stored as compressed Erlang External Term Format, which keeps structs, atoms and tuples intact. Pids, ports, references and local functions are stored as `PhoenixReplay.Recording.Runtime` structs that display like the original values without referring to the recording node. They stay distinct from literal strings in map keys and sets, though distinct local functions with identical inspected representations can still collapse as keys or set members. External functions are kept unchanged.

Regexes keep their source and options, but their compiled `re_pattern` becomes `nil`, including in forms' changeset validations. Node-bound values and compiled regexes are kept for display, not execution: a template that calls a recorded local function or runs `Regex.match?/2` on a recorded regex fails during replay and shows the "Replay could not redraw" placeholder. Views that need to rebuild such values can define `replay_render/1`; see `PhoenixReplay.Replay.View`.

These changes apply to new recordings only; already saved recordings are not migrated. Decoding uses `:safe` mode: a recording that refers to atoms the node does not know, for example from a view that no longer exists, is skipped instead of creating atoms.

## Custom backends

Implement `PhoenixReplay.Storage`: `save/2`, `fetch/2`, `list/1`, `delete/2` and `clear/1`. `list/1` returns `PhoenixReplay.Recording.Summary` structs, most recent first, and should not decode full recordings. `PhoenixReplay.Storage.Codec` provides the encoding the built-in backends use.

Two optional callbacks let a backend serve the dashboard without listing everything:

- `query/3` reads a page of summaries matching a `PhoenixReplay.Recording.Filter`, with an offset, a limit and start-time bounds, and counts every match
- `values/4` counts the values of a filter field, such as views or event names, among the recordings matching the rest of a filter, for the dashboard's value picker

Without them, both are worked out from `list/1`. The optional `append/3`, `fetch_partial/2` and `partials/1` take running sessions in chunks.
