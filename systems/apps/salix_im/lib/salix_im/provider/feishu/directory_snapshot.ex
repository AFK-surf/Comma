defmodule SalixIM.Provider.Feishu.DirectorySnapshot do
  @moduledoc """
  The stored copy of a Feishu connect's Contacts data range, which
  `Directory.lookup/4` matches a name against before it walks the directory.

  One record per connect holds everyone `Directory.list/2` lists (name,
  English name, emails, employee number, job title, open_id and department
  paths), merged by open_id in listing order, at most 20,000 people.
  `sync/2` reads the data range with `Directory.list/2`, at most 25 calls
  (3,000 directory requests) per run, and replaces `people` wholesale only
  when a run read the whole range, so people who left the range drop out
  then. A run that stops before the end keeps its people in `pending` with
  `continue_from`, the next run goes on from there, and lookups keep using
  the last whole copy. A data range that changed under a run starts it
  again from the beginning.

  One run at a time per connect, across nodes: a run claims the record by
  `sync_started_at` and refreshes the claim as it stores each call; a claim
  older than 10 minutes is free. A sync starts in the background
  (`schedule/1`) when the connect is made or its app changes, and when a
  lookup finds the copy missing, unfinished or older than a day. A run that
  ended without the whole range starts again no sooner than 10 minutes
  after it ended.

  The copy is disposable: Feishu owns the directory, and the next sync
  rebuilds the copy. Retiring the connect deletes it.
  """

  alias SalixIM.Provider.LarkSuite.DirectorySnapshot

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @doc "The connect's stored copy, or `nil` when there is none or it cannot be read."
  @spec read(map()) :: map() | nil
  def read(connect), do: DirectorySnapshot.read(connect, @region)

  @doc """
  Starts a background sync when `snapshot` (from `read/1`) is missing,
  unfinished or older than a day, and no run holds it. Never waits for it.
  """
  @spec refresh_if_due(map(), map() | nil) :: :ok
  def refresh_if_due(connect, snapshot),
    do: DirectorySnapshot.refresh_if_due(connect, snapshot, @region)

  @doc """
  Starts `sync/2` for the connect in the background. A full pool or a
  disabled sync (`config :salix_im, :directory_sync, false`) starts nothing;
  a later trigger asks again.
  """
  @spec schedule(map()) :: :ok
  def schedule(connect), do: DirectorySnapshot.schedule(connect, @region)

  @doc """
  Reads the connect's data range into its stored copy, going on from where
  an unfinished run stopped. Returns `:ok` when the copy is whole,
  `:incomplete` when the run used its call budget (`max_calls:`
  lowers it), `:busy` when another run holds the copy, or `{:error, reason}`
  when a read failed; the record keeps the error and the progress.
  """
  @spec sync(map(), keyword()) :: :ok | :incomplete | :busy | {:error, term()}
  def sync(connect, opts \\ []), do: DirectorySnapshot.sync(connect, opts, @region)

  @doc false
  def delete(connect_id), do: DirectorySnapshot.delete(connect_id, @region)
end
