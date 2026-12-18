defmodule BotArmyLibraryRuntime.ProgressTest do
  use ExUnit.Case, async: false

  alias BotArmyLibraryRuntime.{Progress, SynapseHealth}

  setup do
    Progress.clear()
    on_exit(&Progress.clear/0)
    :ok
  end

  defp envelope(extra \\ []) do
    SynapseHealth.build_envelope([source: "bot_army_probe", service: "probe"] ++ extra)
  end

  test "a bot that has not touched reports no progress, so it stays LIVE rather than OK" do
    assert Progress.snapshot() == nil
    refute Map.has_key?(envelope()["payload"], "progress")
  end

  test "a touch is carried on system.health as an ISO8601 last_progress_at" do
    at = ~U[2026-12-18 13:00:00Z]
    assert :ok = Progress.touch(:poller, at: at, queue_depth: 4)

    assert %{
             "last_progress_at" => "2026-12-18T13:00:00Z",
             "queue_depth" => 4,
             "workers" => %{"poller" => %{"last_progress_at" => "2026-12-18T13:00:00Z"}}
           } = envelope()["payload"]["progress"]
  end

  test "later pulses repeat the old time: a hung worker does not look alive" do
    Progress.touch(:poller, at: ~U[2026-12-18 13:00:00Z])
    first = envelope()["payload"]["progress"]["last_progress_at"]

    Process.sleep(20)
    second = envelope()["payload"]["progress"]["last_progress_at"]

    assert first == second
    assert second == "2026-12-18T13:00:00Z"
  end

  test "last_progress_at is the newest touch across workers, and each worker keeps its own" do
    Progress.touch(:a, at: ~U[2026-12-18 12:00:00Z])
    Progress.touch("b", at: ~U[2026-12-18 13:00:00Z], queue_depth: 2)

    progress = Progress.snapshot()
    assert progress["last_progress_at"] == "2026-12-18T13:00:00Z"
    assert progress["workers"]["a"]["last_progress_at"] == "2026-12-18T12:00:00Z"
    assert progress["queue_depth"] == 2
    refute Map.has_key?(progress["workers"]["a"], "queue_depth")
  end

  test "a queue depth that is not a non-negative integer is dropped, not guessed" do
    Progress.touch(:a, queue_depth: -1)
    Progress.touch(:b, queue_depth: "many")
    refute Map.has_key?(Progress.snapshot(), "queue_depth")
  end

  test "an explicit :progress option overrides the stored snapshot, and nil removes the key" do
    Progress.touch(:poller)
    forced = %{"last_progress_at" => "2026-01-01T00:00:00Z"}

    assert envelope(progress: forced)["payload"]["progress"] == forced
    refute Map.has_key?(envelope(progress: nil)["payload"], "progress")
  end

  test "depth alone reports no progress, so a bot that never finished anything stays LIVE" do
    assert :ok = Progress.depth(:lane, 5)
    assert Progress.snapshot() == nil
    refute Map.has_key?(envelope()["payload"], "progress")
  end

  test "depth moves the queue without moving the time: a pile-up behind a hung worker is visible" do
    Progress.touch(:lane, at: ~U[2026-12-18 13:00:00Z], queue_depth: 0)
    Progress.depth(:lane, 7)

    progress = Progress.snapshot()
    assert progress["last_progress_at"] == "2026-12-18T13:00:00Z"
    assert progress["queue_depth"] == 7
    assert progress["workers"]["lane"]["queue_depth"] == 7
  end

  test "touch keeps the last known depth unless it is given one" do
    Progress.depth(:lane, 3)
    Progress.touch(:lane, at: ~U[2026-12-18 13:00:00Z])
    assert Progress.snapshot()["queue_depth"] == 3

    Progress.touch(:lane, at: ~U[2026-12-18 13:01:00Z], queue_depth: 0)
    assert Progress.snapshot()["queue_depth"] == 0
  end

  test "a depth from a worker that never touched still counts in the total" do
    Progress.touch(:a, at: ~U[2026-12-18 13:00:00Z], queue_depth: 1)
    Progress.depth(:b, 4)

    progress = Progress.snapshot()
    assert progress["queue_depth"] == 5
    assert Map.keys(progress["workers"]) == ["a"]
  end

  test "an invalid depth is dropped, never guessed" do
    Progress.touch(:a, at: ~U[2026-12-18 13:00:00Z])
    Progress.depth(:a, -3)
    refute Map.has_key?(Progress.snapshot(), "queue_depth")
  end

  test "a declared cadence rides on the worker, not on the top level" do
    Progress.touch(:ingestion, at: ~U[2026-12-18 13:00:00Z], cadence_seconds: 21_600)

    progress = Progress.snapshot()
    assert progress["workers"]["ingestion"]["cadence_seconds"] == 21_600
    refute Map.has_key?(progress, "cadence_seconds")
  end

  test "touch keeps the declared cadence unless it is given a new one" do
    Progress.touch(:ingestion, at: ~U[2026-12-18 13:00:00Z], cadence_seconds: 60)
    Progress.touch(:ingestion, at: ~U[2026-12-18 13:01:00Z])
    assert Progress.snapshot()["workers"]["ingestion"]["cadence_seconds"] == 60

    Progress.touch(:ingestion, at: ~U[2026-12-18 13:02:00Z], cadence_seconds: 120)
    assert Progress.snapshot()["workers"]["ingestion"]["cadence_seconds"] == 120
  end

  test "an invalid cadence is dropped, and a worker without one publishes none" do
    Progress.touch(:a, at: ~U[2026-12-18 13:00:00Z], cadence_seconds: 0)
    Progress.touch(:b, at: ~U[2026-12-18 13:00:00Z], cadence_seconds: "soon")
    Progress.touch(:c, at: ~U[2026-12-18 13:00:00Z])

    for worker <- ~w(a b c) do
      refute Map.has_key?(Progress.snapshot()["workers"][worker], "cadence_seconds")
    end
  end

  test "touch never raises when the table is gone" do
    sup = BotArmyLibraryRuntime.Supervisor
    :ok = Supervisor.terminate_child(sup, Progress)

    try do
      assert :ok = Progress.touch(:poller)
      assert Progress.snapshot() == nil
      assert :ok = Progress.clear()
    after
      {:ok, _pid} = Supervisor.restart_child(sup, Progress)
    end
  end
end
