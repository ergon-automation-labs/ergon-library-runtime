defmodule BotArmyLibraryRuntime.NATS.Conversation.ManagerResilienceTest do
  # Not async: these tests reach into the manager the application started, because
  # the defect they guard is about the *cached connection inside* it.
  use ExUnit.Case, async: false

  @moduletag :nats

  alias BotArmyLibraryRuntime.NATS.Conversation.Manager

  # 2026-12-17: `BotArmyGtd.IntentEvaluator` died 15 times in a day, once per idle
  # intent, and every one of them had the same shape in the log:
  #
  #     GenServer BotArmyLibraryRuntime.NATS.Conversation.Manager terminating
  #     ** (stop) exited in: GenServer.call(#PID<0.2242.0>, {:pub, "conv.request.llm…"}, 5000)
  #         ** (EXIT) no process: the process is not alive …
  #         (gnat) Gnat.pub/4
  #         manager.ex:727: publish_nats/3
  #         manager.ex:378: do_start_conversation/9
  #
  # The manager cached a Gnat pid from startup, published on it with a bare
  # `rescue`, and the exit escaped `handle_call/3`. The caller blocked in
  # `start_conversation/6` went with it, so a dead NATS link took the bot's
  # evaluator, scheduler and whatever else it was in the middle of.
  #
  # The manager now publishes through `Connection.publish/4`, subscribes through
  # `Connection.subscribe/1`, and monitors the pid it caches. These tests stand
  # the stale-cache state up directly, because that is the state the incident had:
  # the link was already gone, so no `:DOWN` was ever going to arrive.

  setup do
    manager = Process.whereis(Manager)
    original = manager && :sys.get_state(manager)

    on_exit(fn ->
      # Leave the shared manager as it was found: a test must not decide what the
      # rest of the suite's connection looks like.
      if manager && Process.alive?(manager) && original do
        :sys.replace_state(manager, fn state ->
          %{state | conn: original.conn, conn_monitor: original.conn_monitor}
        end)
      end
    end)

    {:ok, manager: manager}
  end

  describe "a request over a link that died" do
    test "answers with an error and leaves the manager as the same live process", %{
      manager: manager
    } do
      refute is_nil(manager), "the conversation manager should be running for the suite"

      dead = dead_pid()

      # The cached pid outlived the link. No monitor is armed, so nothing will tell
      # the manager the pid is gone — the exact stale-cache state from the incident.
      :sys.replace_state(manager, &%{&1 | conn: dead, conn_monitor: nil})

      assert {:error, reason} = start_conversation()
      assert reason in [:not_connected, :no_connection] or match?({:exit, _}, reason)

      # The property that matters: a publish that cannot reach the broker does not
      # restart the manager, and therefore does not kill its caller.
      assert Process.whereis(Manager) == manager
      assert Process.alive?(manager)
    end

    test "still answers reads afterwards", %{manager: manager} do
      :sys.replace_state(manager, &%{&1 | conn: dead_pid(), conn_monitor: nil})

      assert {:error, _} = start_conversation()

      assert {:error, :not_found} =
               Manager.get_conversation("00000000-0000-0000-0000-000000000000")

      assert is_list(Manager.list_active() |> elem(1)) or
               match?({:error, _}, Manager.list_active())
    end
  end

  describe "the monitor on the cached connection" do
    test "clears the stale pid when the link dies", %{manager: manager} do
      link = spawn(fn -> receive do: (:die -> :ok) end)

      :sys.replace_state(manager, fn state ->
        %{state | conn: link, conn_monitor: Process.monitor(link)}
      end)

      assert :sys.get_state(manager).conn == link

      send(link, :die)

      assert eventually(fn -> :sys.get_state(manager).conn == nil end),
             "the manager kept a pid that had already died"

      assert :sys.get_state(manager).conn_monitor == nil
    end
  end

  # ───────────────────────────────────────────────────────────────────────────

  defp start_conversation do
    Manager.start_conversation(
      "gtd",
      "llm",
      "query",
      %{"intent" => "classify", "text" => "one sentence"},
      timeout_ms: 500,
      max_turns: 1
    )
  end

  defp dead_pid do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> pid
    after
      1_000 -> flunk("the helper process did not die")
    end
  end

  defp eventually(fun, attempts \\ 100)

  defp eventually(_fun, 0), do: false

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end
end
