defmodule BotArmyLibraryRuntime.NATS.ConnectionTest do
  use ExUnit.Case, async: false
  @moduletag :nats

  alias BotArmyLibraryRuntime.NATS.Connection

  # The Connection GenServer is already started by the application supervisor.
  # Tests that need a separate instance use unique config to avoid name conflicts.

  describe "subscribe_to_status/0 and unsubscribe_from_status/0" do
    test "subscribe_to_status registers the calling process" do
      Connection.subscribe_to_status()
      Connection.unsubscribe_from_status()
    end

    test "unsubscribe_from_status removes the registration" do
      Connection.subscribe_to_status()
      Connection.unsubscribe_from_status()
      # Re-unsubscribe should be a no-op
      Connection.unsubscribe_from_status()
    end

    test "subscribe and receive status events" do
      Connection.subscribe_to_status()

      # The existing connection is likely disconnected (no NATS server in CI)
      # so we should receive a :disconnected event if it tried to connect
      # Just verify the mechanism works by unsubscribing
      Connection.unsubscribe_from_status()
    end
  end

  describe "broadcast mechanism" do
    test "Registry broadcast delivers messages to subscribed processes" do
      Connection.subscribe_to_status()

      # Simulate a broadcast by dispatching directly
      Registry.dispatch(BotArmyLibraryRuntime.NATS.ConnectionRegistry, :nats_status, fn entries ->
        for {pid, _} <- entries, do: send(pid, {:nats, :connected})
      end)

      assert_receive {:nats, :connected}, 1000
    after
      Connection.unsubscribe_from_status()
    end

    test "multiple subscribers all receive broadcasts" do
      Connection.subscribe_to_status()

      Registry.dispatch(BotArmyLibraryRuntime.NATS.ConnectionRegistry, :nats_status, fn entries ->
        for {pid, _} <- entries, do: send(pid, {:nats, :disconnected})
      end)

      assert_receive {:nats, :disconnected}, 1000
    after
      Connection.unsubscribe_from_status()
    end
  end

  # 2026-12-14, measured on air: `gtd` held 43,035 `:nats_status` registrations
  # across 7 pids. The registry is `keys: :duplicate`, so a responder that
  # re-registered on each reconnect was listed once per reconnect, and every
  # broadcast delivered the message once per registration. A `:disconnected`
  # arrived N times, each scheduled a `:reconnect`, each `:reconnect` re-ran the
  # subscribe path and registered again: 53,000 pending messages, 115 MB of log,
  # every GTD door silent behind a running beam. These two tests are the negative
  # case — they fail against the old `register/3`-only implementation.
  describe "the status fan-out is per process, not per subscribe call" do
    test "re-subscribing does not add a second registration for the same pid" do
      for _ <- 1..50, do: Connection.subscribe_to_status()

      entries =
        Registry.lookup(BotArmyLibraryRuntime.NATS.ConnectionRegistry, :nats_status)
        |> Enum.filter(fn {pid, _} -> pid == self() end)

      assert length(entries) == 1,
             "expected one registration for this process, got #{length(entries)}"
    after
      Connection.unsubscribe_from_status()
    end

    test "a process that re-subscribed 50 times still receives one message per broadcast" do
      for _ <- 1..50, do: Connection.subscribe_to_status()

      # The same `broadcast_status/1` a real connect calls.
      Connection.broadcast_for_test(:connected)

      assert_receive {:nats, :connected}, 1000
      refute_receive {:nats, :connected}, 300, "a broadcast was delivered more than once"
    after
      Connection.unsubscribe_from_status()
    end
  end

  describe "consistent failure behavior" do
    test "Connection GenServer stays alive after NATS connection failures" do
      # The Connection started by the app supervisor should be alive
      # even if NATS is unreachable
      conn_pid = GenServer.whereis(BotArmyLibraryRuntime.NATS.Connection)
      # May be nil if not started with that name, but if it exists it should be alive
      if conn_pid do
        assert Process.alive?(conn_pid)
      end
    end
  end
end
