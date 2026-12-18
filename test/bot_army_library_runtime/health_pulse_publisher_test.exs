defmodule BotArmyLibraryRuntime.HealthPulsePublisherTest do
  use ExUnit.Case, async: false

  alias BotArmyLibraryRuntime.HealthPulsePublisher

  # Short interval; publishes degrade gracefully to {:error, _} without a
  # NATS connection in :test — the contract is "never crash, keep pulsing".
  @interval 20

  test "pulses on interval and survives failed publishes" do
    pid =
      start_supervised!(
        {HealthPulsePublisher,
         [app_name: :bot_army_test_bot, service: "test_bot", interval_ms: @interval]}
      )

    # Two pulses (~40ms) + settle; the GenServer must still be alive and
    # scheduled for more pulses.
    :timer.sleep(120)
    assert Process.alive?(pid)

    state = :sys.get_state(pid)
    assert state.service == "test_bot"
    assert state.app_name == :bot_army_test_bot
  end

  test "default service name derived from app_name" do
    pid =
      start_supervised!(
        {HealthPulsePublisher, [app_name: :bot_army_graphify_cache, interval_ms: 60_000]}
      )

    :timer.sleep(10)
    state = :sys.get_state(pid)
    assert state.service == "graphify_cache"
  end

  describe "pulse options" do
    defp state(extra \\ []) do
      pid =
        start_supervised!(
          {HealthPulsePublisher, [app_name: :bot_army_opts_bot, interval_ms: 60_000] ++ extra}
        )

      :sys.get_state(pid)
    end

    test "source defaults to the app name and can be overridden" do
      assert HealthPulsePublisher.publish_opts(state())[:source] == "bot_army_opts_bot"
      stop_supervised!(HealthPulsePublisher)

      assert HealthPulsePublisher.publish_opts(state(source: "bot_army_registry_name"))[:source] ==
               "bot_army_registry_name"
    end

    test "health_signal defaults to nominal and accepts a value, a function or an MFA" do
      assert HealthPulsePublisher.publish_opts(state())[:health_signal] == "nominal"
      assert HealthPulsePublisher.resolve_signal("critical") == "critical"
      assert HealthPulsePublisher.resolve_signal(:degraded) == "degraded"
      assert HealthPulsePublisher.resolve_signal(fn -> "critical" end) == "critical"
      assert HealthPulsePublisher.resolve_signal({String, :duplicate, ["x", 1]}) == "x"
    end

    test "a signal that raises, exits or returns junk is degraded, never nominal" do
      assert HealthPulsePublisher.resolve_signal(fn -> raise "no" end) == "degraded"
      assert HealthPulsePublisher.resolve_signal(fn -> exit(:gone) end) == "degraded"
      assert HealthPulsePublisher.resolve_signal(fn -> 42 end) == "degraded"
      assert HealthPulsePublisher.resolve_signal(fn -> nil end) == "degraded"
      assert HealthPulsePublisher.resolve_signal(42) == "degraded"
    end

    test "the signal is evaluated on every pulse, not once" do
      {:ok, agent} = Agent.start_link(fn -> "nominal" end)
      st = state(health_signal: fn -> Agent.get(agent, & &1) end)
      assert HealthPulsePublisher.publish_opts(st)[:health_signal] == "nominal"
      Agent.update(agent, fn _ -> "degraded" end)
      assert HealthPulsePublisher.publish_opts(st)[:health_signal] == "degraded"
    end

    test "the envelope carries the running version" do
      opts = HealthPulsePublisher.publish_opts(state())
      envelope = BotArmyLibraryRuntime.SynapseHealth.build_envelope(opts)
      assert envelope["payload"]["version"] == "unknown"
    end
  end
end
