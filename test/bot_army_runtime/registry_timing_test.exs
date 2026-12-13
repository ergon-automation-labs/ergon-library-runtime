defmodule BotArmyLibraryRuntime.RegistryTimingTest do
  @moduledoc """
  Time-manipulated regression tests for the registry's stale sweep and
  presence echo handling (P10 phase-04 core-full eviction saga, RERUN15-18).

  The registry reads its sweep/rebroadcast timing from Application env in
  init/1, so this suite shrinks the timers (300ms threshold) and restarts
  the GenServer ONCE for the whole module via setup_all — a per-test kill
  trips the supervisor's max_restarts budget and takes the whole tree down.
  """

  use ExUnit.Case, async: false
  @moduletag :core

  @tiny_threshold 300

  # Runs once for the module; on_exit restores default timing.
  setup_all :shrink_registry_timing

  test "stale sweep keeps locally-registered bots (never evicts local entries)" do
    subjects = [%{subject: "test.task.create", type: :request_reply}]
    BotArmyLibraryRuntime.Registry.register("local_bot", subjects)

    # Wait well past the shrunken threshold + sweep cadence
    Process.sleep(700)

    assert {:ok, bots} = BotArmyLibraryRuntime.Registry.list_bots()

    assert Enum.find(bots, &(&1["name"] == "local_bot")),
           "locally-registered bot must survive the stale sweep"
  end

  test "presence echo does not flip a locally-owned entry to remote" do
    subjects = [%{subject: "test.task.create", type: :request_reply}]
    BotArmyLibraryRuntime.Registry.register("echoed_bot", subjects)

    # Synthesize the bot's own broadcast arriving back (presence sub has no
    # queue group, so self-delivery is guaranteed in production)
    echo = %{
      topic: "bot_army.registry.presence",
      body:
        Jason.encode!(%{
          "bot_name" => "echoed_bot",
          "version" => "0.1.0",
          "subjects" => [%{"subject" => "test.task.create", "type" => "request_reply"}],
          "heartbeat_at" => System.system_time(:millisecond)
        })
    }

    registry_pid = Process.whereis(BotArmyLibraryRuntime.Registry)
    send(registry_pid, {:msg, echo})

    # Let the sweep tick a few times past the threshold
    Process.sleep(700)

    assert {:ok, bots} = BotArmyLibraryRuntime.Registry.list_bots()

    assert Enum.find(bots, &(&1["name"] == "echoed_bot")),
           "self-echo must not flip the local entry to remote (which would stop rebroadcast and get it swept)"
  end

  test "remote entries with no local registration are still swept when stale" do
    # A bot that only ever arrived via presence (never registered here)
    remote_echo = %{
      topic: "bot_army.registry.presence",
      body:
        Jason.encode!(%{
          "bot_name" => "remote_bot",
          "version" => "0.1.0",
          "subjects" => [%{"subject" => "remote.task.create", "type" => "request_reply"}],
          "heartbeat_at" => System.system_time(:millisecond)
        })
    }

    registry_pid = Process.whereis(BotArmyLibraryRuntime.Registry)
    send(registry_pid, {:msg, remote_echo})

    {:ok, bots} = BotArmyLibraryRuntime.Registry.list_bots()
    assert Enum.find(bots, &(&1["name"] == "remote_bot")), "remote arrival should be listed"

    # No further presence arrives -> it goes stale and is evicted
    Process.sleep(700)

    {:ok, bots} = BotArmyLibraryRuntime.Registry.list_bots()

    refute Enum.find(bots, &(&1["name"] == "remote_bot")),
           "genuinely dead remote bots must still be swept"
  end

  test "presence announce throttle: one publish per bot per interval, not one per cast" do
    registry = Process.whereis(BotArmyLibraryRuntime.Registry)
    before_count = :sys.get_state(registry).announce_count

    subjects = [%{subject: "burst.task.create", type: :request_reply}]

    # A caller-side register loop (2026-10-19: presence at ~140 msg/s, 3-8
    # identical copies of one heartbeat) must not turn into bus traffic.
    for _ <- 1..6, do: BotArmyLibraryRuntime.Registry.register("burst_bot", subjects)

    # list_bots is a call: it forces the mailbox to drain first.
    assert {:ok, _bots} = BotArmyLibraryRuntime.Registry.list_bots()

    after_state = :sys.get_state(registry)
    assert after_state.announce_count - before_count == 1
    assert Map.has_key?(after_state.last_announced_ms, "burst_bot")
  end

  test "presence announce throttle is pure arithmetic" do
    alias BotArmyLibraryRuntime.Registry

    assert Registry.presence_announce_due?(nil, 1_000, 5_000)
    refute Registry.presence_announce_due?(1_000, 5_999, 5_000)
    assert Registry.presence_announce_due?(1_000, 6_000, 5_000)
  end

  test "a presence claim cannot rewrite a locally-registered bot's version" do
    subjects = [%{subject: "claimed.task.create", type: :request_reply}]
    BotArmyLibraryRuntime.Registry.register("claimed_bot", subjects, "0.2.26")

    # Live 2026-12-13: github's 0.2.26 registration was overwritten by a 0.2.23
    # claim left over from an earlier release. Both deployed beams contained
    # only 0.2.26, and the owning node then re-announced the overwritten value,
    # so the fleet's answer stayed wrong for ~8h. The owner is the authority.
    stale_claim = %{
      topic: "bot_army.registry.presence",
      body:
        Jason.encode!(%{
          "bot_name" => "claimed_bot",
          "version" => "0.2.23",
          "subjects" => [%{"subject" => "claimed.task.create", "type" => "request_reply"}],
          "heartbeat_at" => System.system_time(:millisecond)
        })
    }

    send(Process.whereis(BotArmyLibraryRuntime.Registry), {:msg, stale_claim})

    assert {:ok, bots} = BotArmyLibraryRuntime.Registry.list_bots()
    bot = Enum.find(bots, &(&1["name"] == "claimed_bot"))

    assert bot["version"] == "0.2.26",
           "a presence broadcast may not out-vote the node that registered the bot"
  end

  test "a presence claim still refreshes liveness for a local entry" do
    subjects = [%{subject: "lively.task.create", type: :request_reply}]
    BotArmyLibraryRuntime.Registry.register("lively_bot", subjects, "1.0.0")

    # No further presence arrives after this one; the local entry must survive
    # the sweep on the strength of the heartbeat it carried.
    Process.sleep(@tiny_threshold)

    send(
      Process.whereis(BotArmyLibraryRuntime.Registry),
      {:msg,
       %{
         topic: "bot_army.registry.presence",
         body:
           Jason.encode!(%{
             "bot_name" => "lively_bot",
             "version" => "1.0.0",
             "subjects" => [%{"subject" => "lively.task.create", "type" => "request_reply"}],
             "heartbeat_at" => System.system_time(:millisecond)
           })
       }}
    )

    Process.sleep(700)

    assert {:ok, bots} = BotArmyLibraryRuntime.Registry.list_bots()
    assert Enum.find(bots, &(&1["name"] == "lively_bot"))
  end

  test "remote entries still learn the version a presence announce carries" do
    send(
      Process.whereis(BotArmyLibraryRuntime.Registry),
      {:msg,
       %{
         topic: "bot_army.registry.presence",
         body:
           Jason.encode!(%{
             "bot_name" => "learning_bot",
             "version" => "3.1.4",
             "subjects" => [%{"subject" => "learn.task.create", "type" => "request_reply"}],
             "heartbeat_at" => System.system_time(:millisecond)
           })
       }}
    )

    assert {:ok, bots} = BotArmyLibraryRuntime.Registry.list_bots()
    assert %{"version" => "3.1.4"} = Enum.find(bots, &(&1["name"] == "learning_bot"))
  end

  defp shrink_registry_timing(_context) do
    Application.put_env(:bot_army_library_runtime, :registry_stale_threshold_ms, @tiny_threshold)
    Application.put_env(:bot_army_library_runtime, :registry_heartbeat_interval_ms, 100)
    Application.put_env(:bot_army_library_runtime, :registry_presence_rebroadcast_ms, 200)
    Application.put_env(:bot_army_library_runtime, :registry_presence_min_interval_ms, 5_000)

    # The registry reads its timing config in init/1 — restart it so the
    # shrunken values take effect. setup_all runs ONCE for the whole module
    # (a per-test kill trips the supervisor's max_restarts budget and takes
    # the whole tree down).
    restart_registry!()

    on_exit(fn ->
      Application.delete_env(:bot_army_library_runtime, :registry_stale_threshold_ms)
      Application.delete_env(:bot_army_library_runtime, :registry_heartbeat_interval_ms)
      Application.delete_env(:bot_army_library_runtime, :registry_presence_rebroadcast_ms)
      Application.delete_env(:bot_army_library_runtime, :registry_presence_min_interval_ms)
      restart_registry!()
    end)

    :ok
  end

  defp restart_registry! do
    case Process.whereis(BotArmyLibraryRuntime.Registry) do
      nil -> :ok
      pid -> GenServer.stop(pid, :kill)
    end

    wait_for_registry(50)
  end

  defp wait_for_registry(0), do: raise("Registry did not restart within timeout")

  defp wait_for_registry(retries) do
    case Process.whereis(BotArmyLibraryRuntime.Registry) do
      nil ->
        Process.sleep(50)
        wait_for_registry(retries - 1)

      pid ->
        try do
          {:ok, _} = BotArmyLibraryRuntime.Registry.list_bots()
          pid
        rescue
          _ ->
            Process.sleep(50)
            wait_for_registry(retries - 1)
        end
    end
  end
end
