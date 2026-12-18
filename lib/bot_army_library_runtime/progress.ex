defmodule BotArmyLibraryRuntime.Progress do
  @moduledoc """
  Last-progress times a bot reports about its own work, carried on `system.health`
  as `payload.progress` so `make stuck-check` can tell a hung worker from a live pulse.

  A worker calls `touch/2` when it finishes a unit of real work, and `depth/2` whenever the
  amount of work waiting changes. Nothing is reported until the first touch, and the time is
  never defaulted to boot or publish time. `depth/2` never moves the time: a pile of waiting
  work with nothing finishing is exactly what a stuck worker looks like.
  """

  use GenServer

  @table :bot_army_progress

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Record that `worker` just made progress. Never raises and never blocks.

  Options: `:queue_depth` (non-negative integer of work still waiting; the last known depth is
  kept when omitted), `:at` (DateTime), `:cadence_seconds` (positive integer: the longest gap this
  worker should ever go between touches; the last declared value is kept when omitted). A worker
  that declares a cadence is judged against it by `make stuck-check`, even with nothing waiting.
  """
  @spec touch(atom() | String.t(), keyword()) :: :ok
  def touch(worker, opts \\ []) when is_atom(worker) or is_binary(worker) do
    name = to_string(worker)
    at = Keyword.get(opts, :at) || DateTime.utc_now()

    queue_depth =
      if Keyword.has_key?(opts, :queue_depth),
        do: valid_depth(Keyword.get(opts, :queue_depth)),
        else: current(name).queue_depth

    cadence =
      if Keyword.has_key?(opts, :cadence_seconds),
        do: valid_cadence(Keyword.get(opts, :cadence_seconds)),
        else: current(name).cadence_seconds

    :ets.insert(@table, {name, %{at: at, queue_depth: queue_depth, cadence_seconds: cadence}})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Record how much work `worker` has waiting, without recording progress. Never raises.

  A worker that only ever reports a depth still publishes no progress, so it stays LIVE.
  """
  @spec depth(atom() | String.t(), non_neg_integer()) :: :ok
  def depth(worker, queue_depth) when is_atom(worker) or is_binary(worker) do
    name = to_string(worker)
    :ets.insert(@table, {name, %{current(name) | queue_depth: valid_depth(queue_depth)}})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The `payload.progress` map, or `nil` when no worker has touched yet.

  `last_progress_at` is the newest touch across workers; `workers` keeps each touched worker's
  own time. `queue_depth` is the sum of every reported depth, touched or not.
  """
  @spec snapshot() :: map() | nil
  def snapshot do
    rows = :ets.tab2list(@table)

    case Enum.filter(rows, fn {_name, %{at: at}} -> at != nil end) do
      [] ->
        nil

      touched ->
        newest = touched |> Enum.map(fn {_name, %{at: at}} -> at end) |> Enum.max(DateTime)

        %{"last_progress_at" => DateTime.to_iso8601(newest), "workers" => workers(touched)}
        |> put_depth(rows)
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Forget every recorded touch and depth."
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

  defp current(name) do
    case :ets.lookup(@table, name) do
      [{^name, entry}] -> entry
      [] -> %{at: nil, queue_depth: nil, cadence_seconds: nil}
    end
  end

  defp workers(rows) do
    Map.new(rows, fn {name, %{at: at, queue_depth: depth} = entry} ->
      worker =
        %{"last_progress_at" => DateTime.to_iso8601(at)}
        |> put_worker_depth(depth)
        |> put_cadence(entry.cadence_seconds)

      {name, worker}
    end)
  end

  defp put_worker_depth(map, nil), do: map
  defp put_worker_depth(map, depth), do: Map.put(map, "queue_depth", depth)

  defp put_cadence(map, nil), do: map
  defp put_cadence(map, seconds), do: Map.put(map, "cadence_seconds", seconds)

  defp put_depth(map, rows) do
    case for({_name, %{queue_depth: d}} <- rows, is_integer(d), do: d) do
      [] -> map
      depths -> Map.put(map, "queue_depth", Enum.sum(depths))
    end
  end

  defp valid_depth(value) when is_integer(value) and value >= 0, do: value
  defp valid_depth(_value), do: nil

  defp valid_cadence(value) when is_integer(value) and value > 0, do: value
  defp valid_cadence(_value), do: nil
end
