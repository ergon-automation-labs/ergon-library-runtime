defmodule BotArmyLibraryRuntime.Health.Responder do
  @moduledoc """
  Shared health check responder for Bot Army services.

  Subscribes to `bot.<bot_name>.health` on NATS (request/reply pattern).
  Reports NATS connectivity, database connectivity, key process liveness, and version.

  Also provides subject registry: `bot.<bot_name>.subjects` returns metadata about
  what subjects this bot handles (request/reply and subscriptions).

  Re-registers with ConnectionRegistry on reconnect so subscriptions are always active.

  ## A door that a standby can shut

  `bot.<name>.health` is one subject on one broker, so a bot deployed on two nodes gets
  **two answers** to every probe: request/reply callers keep whichever arrives first and
  Gnat logs `got a response for a request, but that is no longer registered` for the
  other. A node that serves nothing while claiming `"status":"healthy"` is worse than
  that — it is a liveness signal from a process, not from a bot (see
  `docs/runbooks/KNOWN_ISSUE_STANDBY_BOT_LIES_ABOUT_WRITES.md`).

  So the door can be shut: `close/0` unsubscribes both subjects and keeps them shut across
  reconnects, `open/0` subscribes again, and `enabled: false` starts the responder with the
  door already shut. The caller that knows whether it serves (a leader election) decides;
  the responder only knows how to close. Terminating the process would *not* have been
  enough: a subscription belongs to the connection process, so a killed responder leaves
  its sid behind and every later promote/demote cycle would stack another dead one.
  """

  alias BotArmyLibraryRuntime.NATS.Connection

  use GenServer

  require Logger

  @reconnect_delay_ms 5_000

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Register subjects that this bot handles.

  subjects should be a list of maps:
  ```
  [
    %{subject: "gtd.task.list", type: :request_reply, description: "List tasks"},
    %{subject: "events.gtd.task.>", type: :subscribe, description: "Task events"}
  ]
  ```
  """
  def register_subjects(subjects) when is_list(subjects) do
    GenServer.cast(__MODULE__, {:register_subjects, subjects})
  end

  @doc """
  Stop answering `bot.<name>.health` and `bot.<name>.subjects`.

  Called by a standby so the fleet sees exactly one answer per probe. Idempotent, and the
  door stays shut across disconnects and reconnects.
  """
  def close, do: GenServer.call(__MODULE__, :close)

  @doc """
  Answer again after `close/0`.

  Called on promotion. Idempotent when the door is already open.
  """
  def open, do: GenServer.call(__MODULE__, :open)

  @doc "Whether the door is open. Public so a caller can assert what it closed."
  def serving?, do: GenServer.call(__MODULE__, :serving?)

  @impl true
  def init(opts) do
    bot_name = Keyword.fetch!(opts, :bot_name)
    health_subject = Keyword.get(opts, :health_subject, "bot.#{bot_name}.health")
    subjects_subject = Keyword.get(opts, :subjects_subject, "bot.#{bot_name}.subjects")

    state = %{
      bot_name: bot_name,
      repo: Keyword.get(opts, :repo),
      process_names: Keyword.get(opts, :process_names, []),
      version: Keyword.get(opts, :version, "unknown"),
      # A callback for deep health checks. Should return :ok, {:degraded, reason}, or :unhealthy.
      health_check: Keyword.get(opts, :health_check),
      # The leader-election service whose lease this bot should report on, or nil.
      lease_service: Keyword.get(opts, :lease_service),
      health_subject: health_subject,
      subjects_subject: subjects_subject,
      subjects: [],
      connection: nil,
      health_subscription: nil,
      subjects_subscription: nil,
      # A standby starts with the door shut: opening it for a millisecond and closing it
      # again is the duplicate answer this option exists to prevent.
      serving: Keyword.get(opts, :enabled, true)
    }

    if state.serving do
      {:ok, state, {:continue, :connect}}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_call(:close, _from, %{serving: false} = state), do: {:reply, :ok, state}

  def handle_call(:close, _from, state) do
    unsubscribed = unsubscribe_all(state)
    Logger.info("[Health] Door closed: not answering #{state.health_subject}")
    {:reply, :ok, %{unsubscribed | serving: false}}
  end

  def handle_call(:open, _from, %{serving: true} = state), do: {:reply, :ok, state}

  def handle_call(:open, _from, state) do
    Logger.info("[Health] Door opened: answering #{state.health_subject}")
    {:reply, :ok, %{state | serving: true}, {:continue, :connect}}
  end

  def handle_call(:serving?, _from, state), do: {:reply, state.serving, state}

  # Both sids are dropped through the connection that owns them. A sid left behind would
  # deliver to a pid that no longer answers (and would stack on every role change).
  defp unsubscribe_all(%{connection: nil} = state),
    do: %{state | health_subscription: nil, subjects_subscription: nil}

  defp unsubscribe_all(state) do
    Enum.each([state.health_subscription, state.subjects_subscription], fn
      nil -> :ok
      sid -> Gnat.unsub(state.connection, sid)
    end)

    %{state | health_subscription: nil, subjects_subscription: nil}
  end

  @impl true
  def handle_continue(:connect, %{serving: false} = state), do: {:noreply, state}

  def handle_continue(:connect, state) do
    case BotArmyLibraryRuntime.NATS.Connection.start_link([]) do
      {:error, {:already_started, _}} ->
        connect_existing(state)

      {:ok, _pid} ->
        connect_existing(state)

      {:error, reason} ->
        Logger.warning("[Health] NATS connection unavailable: #{inspect(reason)}")
        Process.send_after(self(), :reconnect, @reconnect_delay_ms)
        {:noreply, state}
    end
  end

  defp connect_existing(state) do
    case Process.whereis(BotArmyLibraryRuntime.NATS.Connection) do
      nil ->
        Logger.warning("[Health] NATS connection process not started yet")
        Process.send_after(self(), :reconnect, @reconnect_delay_ms)
        {:noreply, state}

      _ ->
        case GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 1000) do
          {:ok, conn} ->
            health_subject = state.health_subject
            subjects_subject = state.subjects_subject

            with {:ok, health_sub} <- Gnat.sub(conn, self(), health_subject),
                 {:ok, subjects_sub} <- Gnat.sub(conn, self(), subjects_subject) do
              BotArmyLibraryRuntime.NATS.Connection.subscribe_to_status()
              Logger.info("[Health] Subscribed to #{health_subject} and #{subjects_subject}")

              {:noreply,
               %{
                 state
                 | connection: conn,
                   health_subscription: health_sub,
                   subjects_subscription: subjects_sub
               }}
            else
              {:error, reason} ->
                Logger.warning("[Health] Failed to subscribe: #{inspect(reason)}")
                Process.send_after(self(), :reconnect, @reconnect_delay_ms)
                {:noreply, state}
            end

          {:error, reason} ->
            Logger.warning("[Health] NATS not connected: #{inspect(reason)}")
            Process.send_after(self(), :reconnect, @reconnect_delay_ms)
            {:noreply, state}
        end
    end
  end

  @impl true
  def handle_info({:msg, %{topic: topic, reply_to: reply_to}}, state) when not is_nil(reply_to) do
    if state.serving do
      payload =
        cond do
          topic == state.health_subject ->
            build_health_response(state)

          topic == state.subjects_subject ->
            build_subjects_response(state)

          true ->
            Jason.encode!(%{"ok" => false, "error" => "unknown_subject"})
        end

      # A door answers through `Connection.reply/3`, which refuses a frame the
      # broker would reject instead of letting it close the shared link.
      Connection.reply(state.connection, reply_to, payload)
    end

    # A shut door answers nothing, even if a stale sid still delivers here.
    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, _msg}, state) do
    {:noreply, state}
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    Logger.warning("[Health] NATS disconnected, scheduling reconnect")
    {:noreply, %{state | connection: nil, health_subscription: nil, subjects_subscription: nil}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Logger.info("[Health] NATS reconnected, re-subscribing")
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(:reconnect, state) do
    Logger.info("[Health] Attempting NATS reconnect")
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def handle_cast({:register_subjects, subjects}, state) do
    {:noreply, %{state | subjects: subjects}}
  end

  defp compute_overall_status(state) do
    nats_ok = check_nats() == :ok
    db_ok = check_db(state.repo) == :ok or is_nil(state.repo)
    procs_ok = check_processes(state.process_names) == :ok
    custom = check_custom_health(state)

    liveness =
      cond do
        nats_ok and db_ok and procs_ok -> :healthy
        nats_ok and (db_ok or procs_ok) -> :degraded
        true -> :unhealthy
      end

    verdict =
      cond do
        custom == :unhealthy -> :unhealthy
        custom == :ok -> liveness
        liveness == :unhealthy -> :unhealthy
        true -> :degraded
      end

    case {verdict, lease_status(state)} do
      {:healthy, {:degraded, _reason}} -> :degraded
      {status, _} -> status
    end
  end

  defp check_custom_health(%{health_check: nil}), do: :ok

  defp check_custom_health(state) do
    try do
      apply(state.health_check, :check, [])
    rescue
      e ->
        Logger.error("[Health] Custom health check raised: #{inspect(e)}")
        :unhealthy
    end
  end

  # The leader lease is a measurement the bot's own health cannot otherwise see: on
  # 2026-12-10 gtd answered `healthy` for fourteen minutes while every lease renewal was
  # rejected and it served none of its 54 subjects. `LeaderElection.lease_health/1` now
  # reports the read, and this makes the health door repeat it. `:skip` when the bot has
  # no lease (`lease_service` unset), `:not_applicable` in heartbeat mode.
  @doc """
  The leader-lease measurement a bot's health door repeats: `:skip` when the bot has no
  lease configured, `{:degraded, reason}` when the election says its last lease read or
  renewal failed, `:ok` otherwise. `reason` names the measured field.

  Public because other surfaces (a scorecard, an SRE page) must report the same fact
  rather than form their own opinion of it.
  """
  def lease_status(%{lease_service: nil}), do: :skip

  def lease_status(%{lease_service: service}) do
    status = BotArmyLibraryRuntime.LeaderElection.get_status(service)

    case Map.get(status, :lease_health, :not_applicable) do
      :degraded -> {:degraded, Map.get(status, :lease_health_reason, "lease degraded")}
      _ -> :ok
    end
  end

  defp check_nats do
    try do
      case Process.whereis(BotArmyLibraryRuntime.NATS.Connection) do
        nil ->
          :error

        _ ->
          case GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 1000) do
            {:ok, _} -> :ok
            {:error, _} -> :error
          end
      end
    rescue
      _ -> :error
    end
  end

  defp check_db(nil), do: :skip

  defp check_db(repo) do
    try do
      case repo.query("SELECT 1") do
        {:ok, _} -> :ok
        {:error, _} -> :error
      end
    rescue
      _ -> :error
    end
  end

  defp check_processes([]), do: :ok

  defp check_processes(process_names) do
    all_alive =
      Enum.all?(process_names, fn name ->
        if is_pid(name) do
          Process.alive?(name)
        else
          GenServer.whereis(name) != nil
        end
      end)

    if all_alive, do: :ok, else: :error
  end

  defp build_health_response(state) do
    lease = lease_status(state)

    health = %{
      status: compute_overall_status(state),
      bot: state.bot_name,
      version: state.version,
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
      checks: %{
        nats: check_nats(),
        database: check_db(state.repo),
        processes: check_processes(state.process_names),
        lease: lease_check(lease),
        custom: check_custom_health(state)
      }
    }

    health =
      case lease do
        {:degraded, reason} ->
          # Name the measurement, not just the verdict: a caller that needs to know
          # *what* is wrong with a `degraded` bot reads this field.
          Map.put(health, :degraded_by, "lease.lease_last_read_error")
          |> Map.put(:degraded_reason, reason)

        _ ->
          health
      end

    Jason.encode!(health)
  end

  defp lease_check({:degraded, reason}), do: %{verdict: :degraded, reason: reason}
  defp lease_check(:ok), do: %{verdict: :ok}
  defp lease_check(:skip), do: :skip

  defp build_subjects_response(state) do
    response = %{
      "ok" => true,
      "data" => state.subjects,
      "schema_version" => "1.0",
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    Jason.encode!(response)
  end
end
