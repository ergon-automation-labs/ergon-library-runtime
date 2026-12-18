defmodule BotArmyLibraryRuntime.Progress do
  @moduledoc """
  Last-progress times a bot reports about its own work, carried on `system.health`
  as `payload.progress` so `make stuck-check` can tell a hung worker from a live pulse.

  A worker calls `touch/2` when it finishes a unit of real work. Nothing is reported until the
  first touch, and the time is never defaulted to boot or publish time.
  """

  use GenServer

  @table :bot_army_progress

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Record that `worker` just made progress. Never raises and never blocks.

  Options: `:queue_depth` (non-negative integer of work still waiting), `:at` (DateTime).
  """
  @spec touch(atom() | String.t(), keyword()) :: :ok
  def touch(worker, opts \\ []) when is_atom(worker) or is_binary(worker) do
    at = Keyword.get(opts, :at) || DateTime.utc_now()

    entry = %{
      at: at,
      queue_depth: depth(Keyword.get(opts, :queue_depth))
    }

    :ets.insert(@table, {to_string(worker), entry})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The `payload.progress` map, or `nil` when no worker has touched yet.

  `last_progress_at` is the newest touch across workers; `workers` keeps each one's own time.
  """
  @spec snapshot() :: map() | nil
  def snapshot do
    case :ets.tab2list(@table) do
      [] ->
        nil

      rows ->
        newest = rows |> Enum.map(fn {_name, %{at: at}} -> at end) |> Enum.max(DateTime)

        %{"last_progress_at" => DateTime.to_iso8601(newest), "workers" => workers(rows)}
        |> put_depth(rows)
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Forget every recorded touch."
  @spec clear() :: :ok
  def clear do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, %{}}
  end

  defp workers(rows) do
    Map.new(rows, fn {name, %{at: at, queue_depth: depth}} ->
      {name, %{"last_progress_at" => DateTime.to_iso8601(at)} |> put_worker_depth(depth)}
    end)
  end

  defp put_worker_depth(map, nil), do: map
  defp put_worker_depth(map, depth), do: Map.put(map, "queue_depth", depth)

  defp put_depth(map, rows) do
    case for({_name, %{queue_depth: d}} <- rows, is_integer(d), do: d) do
      [] -> map
      depths -> Map.put(map, "queue_depth", Enum.sum(depths))
    end
  end

  defp depth(value) when is_integer(value) and value >= 0, do: value
  defp depth(_value), do: nil
end
