defmodule BotArmyLibraryRuntime.LeaderElection do
  @moduledoc """
  Distributed leader election for a service that runs on exactly one host at
  a time (e.g. `gtd` on air + mini, one active, one passive).

  Two coordination modes, selected automatically at startup:

  ### KV lease mode (default; requires JetStream)

  Leadership lives in a NATS KV bucket (default `LEADER_ELECTION`, one key
  per service). Every candidate runs the same state machine against it:

    * **Acquire** — CAS-write a lease record `{"holder": node, "renewed_at":
      ..., "expires_at": ...}` using the `Nats-Expected-Last-Subject-Sequence`
      header. The server-side compare-and-swap guarantees exactly one winner
      even if two candidates race. The winning stream sequence is the
      **fencing revision** (`lease_revision` in `get_status/1`).
    * **Renew** — the leader rewrites the lease every `:lease_renew_ms` (CAS
      against its own revision). A confirmed foreign lease → demote.
    * **Failover** — a standby acquires once the lease is expired
      (`:lease_ttl_ms`) AND no fresh foreign heartbeat is flowing. The
      heartbeat gate keeps mixed-version rollouts safe: an old-runtime
      primary (which publishes heartbeats but doesn't write the KV lease)
      still blocks a new-runtime standby from barging in, and a new-runtime
      leader keeps publishing heartbeats so an old-runtime standby stays put.

  Because the lease lives in JetStream, a NATS outage freezes elections
  instead of triggering false promotions — nobody can read or write the lease
  while the broker is down, so roles stay put until it returns. Failover only
  happens when the broker is up but the primary is dead, which is exactly
  when you want it.

  ### Heartbeat lease mode (fallback)

  If JetStream is unavailable (bucket unreadable and uncreatable), the
  process falls back to the legacy heartbeat lease: a `:standby` self-promotes
  after `:heartbeat_timeout_ms` of heartbeat silence, gated by hysteresis
  (`@stale_checks_required` consecutive stale checks) with a jittered check
  interval so two standbys don't promote in lockstep. A `:primary` role bias
  acquires immediately, no heartbeat wait.

  ### Subjects

    * `bot.<service>.leader.heartbeat` — published by the leader every 30s
      regardless of mode.
    * `bot.<service>.leader.force` — publish `{"node": "air" | "mini"}` to
      pin that node as leader, `{"node": null}` to clear. Overrides auto-expire
      after `:force_ttl_ms` (default 15 min) so a lost clear can't strand a
      bad leader forever.
    * `bot.<service>.leader.events` — role transitions are published here
      (`{"node": ..., "role": ..., "reason": ...}`) for ops/health consumers.

  ### Options

      service: "gtd"                      (required)
      node_name: "air"                    (required)
      default_role: :primary | :standby   (required; env-driven per host)
      on_role_change: {Mod, fun, extra}   (required; called as fun.(extra ++ [role]))
      lease_ttl_ms: 45_000                lease expiry window
      lease_renew_ms: 15_000              leader renewal cadence
      lease_probe_ms: 10_000              standby poll cadence
      acquire_jitter_max_ms: 2_000        standby acquire-jitter ceiling
      force_ttl_ms: 900_000               force-override auto-expiry
      kv_bucket: "LEADER_ELECTION"
      heartbeat_timeout_ms: 90_000        fallback heartbeat window
      check_interval_ms: 10_000           base role-check cadence

  `leader?/1` returns the applied role (what callbacks have actually fired
  against), never a live recomputation — consumers and callbacks can't
  disagree. Role transitions fire `on_role_change` immediately (including at
  startup); a callback that raises is retried with backoff instead of
  delaying the role computation itself.
  """

  use GenServer
  require Logger

  alias BotArmyLibraryRuntime.NATS.Connection
  alias BotArmyLibraryRuntime.NATS.Publisher

  @heartbeat_interval_ms 30_000
  @heartbeat_timeout_ms 90_000
  @check_interval_ms 10_000

  # KV lease
  @lease_ttl_ms 45_000
  @lease_probe_ms 10_000
  @acquire_jitter_max_ms 2_000
  @kv_bucket "LEADER_ELECTION"

  # A role is announced once, by cast, the instant it is applied. At boot the
  # consumer that should act on it may not be registered yet — `GenServer.cast/2`
  # to a name nobody has taken returns `:ok` and the message is gone. Measured
  # 2026-10-20: a companion restart applied `:primary` at 10:11:33.119, the
  # consumer connected at .125, and `companion.reflections.list` had no responder
  # for 23 minutes. Re-announcing the applied role a few seconds later costs two
  # idempotent casts and removes the race entirely.
  @reannounce_ms [2_000, 10_000]

  # A wedge is three consecutive CAS rejections behind the SAME store sequence
  # (~33s at the 11s renewal cadence). Measured 2026-12-10: gtd logged
  # `wrong last sequence: 2409950` every 11s for fourteen minutes, served nothing,
  # and told nobody. One identical rejection is noise; three is a stuck node.
  @wedge_threshold 3

  # Healing a record that will not decode: bounded. A corrupt lease is not a rival,
  # and it can never be renewed against, so the only safe move is to write a fresh
  # record — fenced on the corrupt message's sequence so a valid record that appeared
  # a millisecond ago is not deleted. After this many attempts the node stops and
  # says so instead of logging the same line forever (2026-12-10: fourteen minutes of
  # identical rejections, no page, no repair).
  @heal_max_attempts 3

  # Force override auto-expiry (same philosophy as the army kill switch:
  # a lost "clear" must never strand a bad decision forever)
  @force_ttl_ms 15 * 60_000

  # Heartbeat fallback hysteresis
  @stale_checks_required 2

  # ───────────────────────────────────────────────────────────────────────────
  # Public API (unchanged signatures — consumers depend on these)
  # ───────────────────────────────────────────────────────────────────────────

  def start_link(opts) do
    service = Keyword.fetch!(opts, :service)
    # :name override is a test hook — two nodes of the same service can't
    # share a registered name inside one VM (production runs one per host).
    name = Keyword.get(opts, :name, name_for(service))
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Parses a `<SERVICE>_NODE_ROLE` env var (\"primary\"/\"standby\") into `:primary` | `:standby`, defaulting to `:primary`."
  @spec role_from_env(String.t()) :: :primary | :standby
  def role_from_env(env_var) do
    case System.get_env(env_var) do
      "standby" -> :standby
      "primary" -> :primary
      _ -> :primary
    end
  end

  @doc """
  The applied role — what callbacks have actually fired against: `:primary`,
  `:standby`, or `:unknown` when no live election is registered for `service`.

  Read from a cache the election writes ONLY when the role changes, so this never
  blocks and never queues behind lease I/O. Until 2026-12-11 it was a 5s
  `GenServer.call/3` into the process that performs lease reads, with the timeout
  folded into `false`: a primary whose renewals were wedged reported itself a
  standby and stopped serving its subjects for fourteen minutes while it still held
  the lease (gtd, 2026-12-10T22:41Z). A node that cannot be told its role is not a
  standby — see `docs/agent/FIELD_NOTES.md`.

  `:unknown` means "nothing to ask", not "standby": a caller must keep the role it
  already had.
  """
  @spec role(term()) :: :primary | :standby | :unknown
  def role(service) do
    case :persistent_term.get({__MODULE__, service}, :unknown) do
      {pid, role} -> if Process.alive?(pid), do: role, else: :unknown
      _ -> :unknown
    end
  end

  @doc """
  `true` / `false` when the election answered, `:unknown` when there is nothing to
  ask (see `role/1`).

  `:unknown` is deliberately NOT `false`: `if leader?()` is now a bug in a caller
  that can act on it, because a node must keep the role it last had rather than
  demote itself on a failed lookup. Use `role/1` and say what `:unknown` means for
  you.
  """
  @spec leader?(term()) :: boolean() | :unknown
  def leader?(service) do
    case role(service) do
      :primary -> true
      :standby -> false
      :unknown -> :unknown
    end
  end

  def get_status(service) do
    GenServer.call(name_for(service), :get_status, 5_000)
  catch
    :exit, _ -> %{role: :unknown, is_leader: false, forced_node: nil}
  end

  @doc "Publishes a force-override. `node` is a node-name string (e.g. \"air\") or `nil` to clear. Overrides auto-expire after :force_ttl_ms."
  def force(service, node) when is_binary(node) or is_nil(node) do
    Publisher.publish(force_subject(service), %{"node" => node})
  end

  defp name_for(service), do: :"#{__MODULE__}.#{service}"
  defp heartbeat_subject(service), do: "bot.#{service}.leader.heartbeat"
  defp force_subject(service), do: "bot.#{service}.leader.force"
  defp events_subject(service), do: "bot.#{service}.leader.events"

  # ───────────────────────────────────────────────────────────────────────────
  # GenServer
  # ───────────────────────────────────────────────────────────────────────────

  @impl true
  def terminate(_reason, state) do
    # A restarted election must not inherit the role its predecessor had.
    :persistent_term.erase({__MODULE__, state.service})
    :ok
  end

  @impl true
  def init(opts) do
    service = Keyword.fetch!(opts, :service)
    node_name = Keyword.fetch!(opts, :node_name)
    default_role = Keyword.fetch!(opts, :default_role)
    on_role_change = Keyword.fetch!(opts, :on_role_change)

    state = %{
      service: service,
      node_name: node_name,
      default_role: default_role,
      on_role_change: on_role_change,
      lease_ttl_ms: Keyword.get(opts, :lease_ttl_ms, @lease_ttl_ms),
      lease_probe_ms: Keyword.get(opts, :lease_probe_ms, @lease_probe_ms),
      acquire_jitter_max_ms: Keyword.get(opts, :acquire_jitter_max_ms, @acquire_jitter_max_ms),
      force_ttl_ms: Keyword.get(opts, :force_ttl_ms, @force_ttl_ms),
      kv_bucket: Keyword.get(opts, :kv_bucket, @kv_bucket),
      heartbeat_timeout_ms: Keyword.get(opts, :heartbeat_timeout_ms, @heartbeat_timeout_ms),
      check_interval_ms: Keyword.get(opts, :check_interval_ms, @check_interval_ms),
      # Test hook: where to fetch the Gnat conn from (module or pid answering
      # :get_connection). Defaults to the army Connection.
      connection_server: Keyword.get(opts, :connection_server, Connection),
      mode: nil,
      conn: nil,
      lease_revision: nil,
      # What the last lease operation actually observed. A health door may only
      # report what it measured — and until 2026-12-10 nothing measured this, so a
      # record that could not be decoded looked healthy for fourteen minutes while
      # every renewal was rejected. See `lease_health/1`.
      lease_holder: nil,
      lease_last_read_at: nil,
      lease_last_read_error: nil,
      lease_last_ok_at: nil,
      renew_failures: 0,
      # Wedge tracking: the sequence we are stuck behind, how many consecutive
      # rejections named it, and whether we have already paged for it.
      wedge_seq: nil,
      wedge_rejections: 0,
      wedge_since: nil,
      wedge_paged_seq: nil,
      heal_attempts: 0,
      heal_gave_up: false,
      # :ok | {:error, reason} — what the last lease read actually returned.
      lease_last_read: :ok,
      # Test seam, like `connection_server`: where a page is published. Defaults to
      # the army bus; a test hands over a function that uses its own connection.
      publish: Keyword.get(opts, :publish, &Publisher.publish/2),
      # Healing an undecodable lease can legitimately be unavailable (a read-only
      # store, a policy that forbids DEL, an operator freeze). `heal: false` models
      # exactly that: the record stays broken, so the wedge alarm is the only voice.
      heal_enabled: Keyword.get(opts, :heal, true),
      last_heartbeat_ms: System.monotonic_time(:millisecond),
      last_heartbeat_node: nil,
      stale_checks: 0,
      forced_node: nil,
      forced_expires_at: nil,
      is_leader: nil,
      pending_callback: nil,
      reannounce_ms: Keyword.get(opts, :reannounce_ms, @reannounce_ms)
    }

    Process.send_after(self(), :setup_nats, 0)
    # Subscribe to the Connection's status broadcasts so the
    # {:nats, :disconnected} / {:nats, :connected} handlers below are live.
    # Without this the election kept reusing a dead Gnat pid across a broker
    # outage ("lease renew failed: {:noproc, ...}" every tick).
    Connection.subscribe_to_status()
    # Single role-check loop for both modes; the mode is adopted as ticks arrive.
    Process.send_after(self(), :check_role, state.check_interval_ms)

    # Announce the initial role immediately: consumers get a callback with the
    # startup role, and `leader?` is truthful from the first call.
    state = apply_role(state)

    if state.is_leader do
      Process.send_after(self(), :publish_heartbeat, 1_000)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:leader?, _from, state) do
    {:reply, state.is_leader == true, state}
  end

  @impl true
  def handle_call(:get_status, _from, state) do
    health = lease_health(state)

    {:reply,
     %{
       role: role_atom(state.is_leader == true),
       is_leader: state.is_leader,
       forced_node: state.forced_node,
       last_heartbeat_ms: state.last_heartbeat_ms,
       mode: state.mode,
       lease_revision: state.lease_revision,
       lease_ttl_ms: state.lease_ttl_ms,
       lease_health: health.verdict,
       lease_health_reason: health.reason,
       lease: %{
         holder: state.lease_holder,
         revision: state.lease_revision,
         last_read_at: state.lease_last_read_at,
         last_read_error: state.lease_last_read_error,
         last_ok_at: state.lease_last_ok_at,
         renew_failures: state.renew_failures,
         wedged_sequence: state.wedge_seq,
         wedge_rejections: state.wedge_rejections
       },
       lease_read: state.lease_last_read
     }, state}
  end

  @impl true
  def handle_info(:setup_nats, state) do
    case fetch_conn_server(state) do
      :not_started ->
        Process.send_after(self(), :setup_nats, 1_000)
        {:noreply, state}

      conn_server ->
        case GenServer.call(conn_server, :get_connection, 5_000) do
          {:ok, conn} ->
            mode = detect_mode(conn, state)
            {:ok, _} = Gnat.sub(conn, self(), force_subject(state.service))
            # Subscribe to heartbeats in BOTH modes: in KV mode the heartbeat
            # gate is what keeps old-runtime primaries from being displaced.
            {:ok, _} = Gnat.sub(conn, self(), heartbeat_subject(state.service))

            Logger.info("[LeaderElection:#{state.service}] #{state.node_name} on #{mode} mode")

            if mode == :kv do
              # Align with the real lease immediately instead of waiting for
              # the next check tick — the role bias announced at init must
              # not outlive the first look at the lease.
              {:noreply, new_state} = handle_lease_tick(%{state | conn: conn, mode: mode})
              {:noreply, new_state}
            else
              {:noreply, %{state | conn: conn, mode: mode}}
            end

          {:error, reason} ->
            Logger.warning(
              "[LeaderElection:#{state.service}] NATS not ready, retrying in 1s: #{inspect(reason)}"
            )

            Process.send_after(self(), :setup_nats, 1_000)
            {:noreply, state}
        end
    end
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    # A broker outage must NOT change roles (nobody can read/write the lease
    # anyway). Wait for the reconnect.
    {:noreply, %{state | conn: nil}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Process.send_after(self(), :setup_nats, 100)
    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, %{topic: topic} = msg}, state) do
    cond do
      topic == force_subject(state.service) ->
        handle_force_message(msg, state)

      topic == heartbeat_subject(state.service) ->
        {:noreply,
         apply_role(%{
           state
           | last_heartbeat_ms: System.monotonic_time(:millisecond),
             last_heartbeat_node: decode_heartbeat_node(msg.body),
             stale_checks: 0
         })}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:check_role, %{mode: :kv} = state) do
    # One loop: every arrival schedules the next.
    Process.send_after(self(), :check_role, jittered(state.lease_probe_ms))
    state = expire_force_if_due(state)

    if is_nil(state.conn) do
      # Broker down: freeze — no reads, no role changes.
      {:noreply, state}
    else
      handle_lease_tick(state)
    end
  end

  @impl true
  def handle_info(:check_role, state) do
    # Heartbeat-lease fallback (also the pre-setup mode == nil path)
    Process.send_after(self(), :check_role, jittered(state.check_interval_ms))
    state = expire_force_if_due(state)

    stale = heartbeat_stale?(state)
    state = %{state | stale_checks: if(stale, do: state.stale_checks + 1, else: 0)}

    {:noreply, apply_role(state)}
  end

  @impl true
  def handle_info(:publish_heartbeat, %{is_leader: true} = state) do
    # Published in BOTH modes: in KV mode it's the mixed-version bridge (an
    # old-runtime standby stays put as long as it sees our heartbeats).
    Process.send_after(self(), :publish_heartbeat, @heartbeat_interval_ms)

    Publisher.publish(heartbeat_subject(state.service), %{
      "node" => state.node_name,
      "service" => state.service,
      "ts" => DateTime.to_iso8601(DateTime.utc_now())
    })

    {:noreply, state}
  end

  def handle_info(:publish_heartbeat, state), do: {:noreply, state}

  @impl true
  def handle_info(:force_expire, state), do: {:noreply, expire_force_if_due(state)}

  @impl true
  def handle_info({:acquire, expected_seq}, state) do
    if state.is_leader do
      {:noreply, state}
    else
      do_acquire(state, expected_seq)
    end
  end

  @impl true
  def handle_info(:reannounce_role, state) do
    # No apply_role/1: this must not re-transition, only repeat what is already
    # true. Consumers treat a repeated role as a no-op (they resubscribe only
    # when their subscription list is empty).
    {:noreply,
     run_on_role_change(state.on_role_change, role_atom(state.is_leader == true), 0, state)}
  end

  @impl true
  def handle_info({:retry_callback, role, attempts}, state) when attempts < 3 do
    {:noreply, run_on_role_change(state.on_role_change, role, attempts, state)}
  end

  def handle_info({:retry_callback, role, _attempts}, state) do
    Logger.error(
      "[LeaderElection:#{state.service}] on_role_change callback permanently failed for #{inspect(role)}"
    )

    {:noreply, %{state | pending_callback: nil}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Force override (both modes; TTL-bounded)
  # ───────────────────────────────────────────────────────────────────────────

  defp handle_force_message(msg, state) do
    forced_node =
      case Jason.decode(msg.body) do
        {:ok, %{"node" => node}} -> node
        _ -> state.forced_node
      end

    expires_at =
      if is_binary(forced_node),
        do: System.monotonic_time(:millisecond) + state.force_ttl_ms,
        else: nil

    Logger.warning(
      "[LeaderElection:#{state.service}] Force override #{if forced_node, do: "set", else: "cleared"} on #{state.node_name}: #{inspect(forced_node)}"
    )

    if expires_at do
      Process.send_after(self(), :force_expire, state.force_ttl_ms + 100)
    end

    {:noreply, apply_role(%{state | forced_node: forced_node, forced_expires_at: expires_at})}
  end

  # The override is TTL-bounded because a lost "clear" must never strand a bad
  # decision forever. `:force_expire` alone cannot promise that: it is one one-shot
  # timer, and a timer that is late, lost, or starved behind a loaded scheduler leaves
  # the override in force until someone sends another one. Checking at tick cadence as
  # well makes the bound hold by *two* mechanisms, which is what a bound needs — the
  # same reason the kill switch expires on its own.
  #
  # The test for this used to sleep a fixed 250 ms against a 150 ms timer and failed
  # one run in five on a loaded machine; it now polls to a deadline. Both halves are
  # deliberate: the election must expire the override, and the test must not assert a
  # scheduler's punctuality.
  defp expire_force_if_due(state) do
    if forced_expired?(state) do
      Logger.warning("[LeaderElection:#{state.service}] Force override expired")

      apply_role(%{state | forced_node: nil, forced_expires_at: nil, lease_revision: nil})
    else
      state
    end
  end

  defp forced_expired?(state) do
    state.forced_expires_at &&
      System.monotonic_time(:millisecond) >= state.forced_expires_at
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Mode detection
  # ───────────────────────────────────────────────────────────────────────────

  defp jittered(base) when is_integer(base) and base > 0,
    do: base + :rand.uniform(max(div(base, 5), 1))

  defp jittered(base), do: base

  # KV mode when the lease bucket is readable/creatable; otherwise the legacy
  # heartbeat lease. Never hard-fail on JetStream being unavailable.
  defp detect_mode(conn, state) do
    case lease_get_message(conn, state.kv_bucket, lease_subject(state)) do
      {:ok, _msg} ->
        :kv

      {:error, _reason} ->
        # Either the bucket is missing or the read failed transiently. Try to
        # create it; if the bucket turns out to already exist, that's fine.
        case safe_create_bucket(conn, state.kv_bucket) do
          {:ok, _info} -> :kv
          {:error, reason} -> bucket_probe_fallback(conn, state, reason)
        end
    end
  rescue
    e -> mode_fallback(state, e)
  end

  # create_bucket may have failed because the bucket already exists
  # (acceptable) or because JetStream is unavailable (fall back).
  defp bucket_probe_fallback(conn, state, reason) do
    case lease_get_message(conn, state.kv_bucket, lease_subject(state)) do
      {:ok, _} -> :kv
      {:error, :no_lease} -> :kv
      _ -> mode_fallback(state, reason)
    end
  end

  defp mode_fallback(state, reason) do
    Logger.warning(
      "[LeaderElection:#{state.service}] KV lease unavailable (#{inspect(reason)}), using heartbeat lease"
    )

    :heartbeat
  end

  defp safe_create_bucket(conn, bucket) do
    Gnat.Jetstream.API.KV.create_bucket(conn, bucket, history: 5, storage: :file)
  rescue
    e -> {:error, e}
  catch
    :exit, r -> {:error, r}
  end

  # ───────────────────────────────────────────────────────────────────────────
  # KV lease: read / write (CAS) / tick
  # ───────────────────────────────────────────────────────────────────────────

  defp lease_subject(state), do: lease_key_name(state.kv_bucket, state.service)
  defp lease_key_name(bucket, key), do: "$KV.#{bucket}.#{key}"

  defp lease_get_message(conn, bucket, key) do
    case Gnat.Jetstream.API.Stream.get_message(conn, "KV_#{bucket}", %{last_by_subj: key}) do
      {:ok, %{data: nil}} -> {:error, :no_lease}
      {:ok, msg} -> {:ok, msg}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, r -> {:error, r}
  end

  @doc false
  # Pure decision helper: what should the process do given the observed lease?
  # Returns :renew (lease is ours), :wait (fresh foreign lease), or :promote
  # (no lease / expired lease — the CAS arbitrates among racing candidates).
  def lease_decision(state, lease, now_wall_ms) do
    cond do
      is_nil(lease) -> :promote
      lease["holder"] == state.node_name -> :renew
      lease_fresh?(lease, now_wall_ms, state.lease_ttl_ms) -> :wait
      true -> :promote
    end
  end

  @doc false
  # A lease is fresh if its renewed_at timestamp is within ttl of `now_wall`
  # (wall-clock ms). Unparseable renewed_at counts as stale.
  def lease_fresh?(lease, now_wall_ms, ttl_ms) when is_map(lease) do
    case parse_ts(lease["renewed_at"]) do
      nil -> false
      renewed_ms -> now_wall_ms - renewed_ms < ttl_ms
    end
  end

  def lease_fresh?(_, _, _), do: false

  defp parse_ts(nil), do: nil

  defp parse_ts(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp parse_ts(_), do: nil

  defp handle_lease_tick(%{is_leader: true} = state) do
    {result, state} = write_lease(state, state.lease_revision)

    case result do
      {:ok, seq} ->
        {:noreply, %{state | lease_revision: seq}}

      {:error, reason} ->
        # Could not renew. Only demote on CONFIRMED foreign ownership — a
        # transient network error must not flip leadership.
        Logger.warning("[LeaderElection:#{state.service}] lease renew failed: #{inspect(reason)}")

        case rejected_sequence(reason) do
          nil ->
            confirm_or_keep(state)

          store_seq ->
            # Name the revision in the log. It is NOT adopted blindly: CAS is a fence,
            # and adopting a rival's sequence on rejection turns "exactly one primary"
            # into "the loser writes on the next tick" (the race test caught precisely
            # that). The heal stays where it was — a confirmed read — but a wedge now
            # says which revision it is stuck behind.
            Logger.warning(
              "[LeaderElection:#{state.service}] renew stuck behind store sequence " <>
                "#{store_seq} (local revision #{inspect(state.lease_revision)})"
            )

            state = note_rejection(state, store_seq)
            confirm_or_keep(state)
        end
    end
  end

  defp handle_lease_tick(state) do
    {read, state} = read_lease(state)

    case read do
      {:ok, lease, seq} ->
        now_wall = System.system_time(:millisecond)

        case lease_decision(state, lease, now_wall) do
          :renew ->
            # The lease says we hold it (e.g. our revision was lost on reconnect)
            {write, state} = write_lease(state, seq)

            case write do
              {:ok, new_seq} -> {:noreply, promote(state, new_seq)}
              {:error, _} -> {:noreply, demote(state)}
            end

          :wait ->
            {:noreply, state}

          :promote ->
            # Mixed-version gate: a fresh heartbeat from a node other than the
            # expired lease's holder suggests an old-runtime primary that
            # doesn't write the KV lease. Wait for its heartbeats to stop.
            if old_primary_maybe_alive?(state, lease["holder"]) do
              {:noreply, state}
            else
              attempt_acquire(state, seq || 0)
            end
        end

      {:error, :no_lease} ->
        if old_primary_maybe_alive?(state, nil) do
          {:noreply, state}
        else
          attempt_acquire(state, 0)
        end

      {:error, {:corrupt_lease, seq}} ->
        # A standby heals too. If the primary died while the record was undecodable,
        # every node is stuck and nobody else is going to repair it — and the heal's
        # fences (delete at the corrupt sequence, write at the tombstone's) keep two
        # healers from clobbering each other.
        heal_corrupt_lease(state, seq)

      {:error, reason} ->
        # Broker trouble: freeze (no role change), probe again on next tick.
        Logger.debug("[LeaderElection:#{state.service}] lease read failed: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  @doc """
  The revision a rejected CAS names, or `nil` when the error says nothing about one.

  JetStream answers `wrong last sequence: 2409950`; that number is the store's own
  current sequence for the subject. It is logged, never adopted on sight — adopting a
  rejection's sequence would let a losing candidate write on the next tick (see the
  "two primaries race" test).
  """
  def rejected_sequence({:cas_rejected, %{"description" => description}})
      when is_binary(description) do
    case Regex.run(~r/wrong last sequence:?\s*(\d+)/, description) do
      [_, seq] -> String.to_integer(seq)
      _ -> nil
    end
  end

  def rejected_sequence({:cas_rejected, description}) when is_binary(description),
    do: rejected_sequence({:cas_rejected, %{"description" => description}})

  def rejected_sequence(_), do: nil

  # Primary bias: primaries attempt acquisition immediately; standbys jitter
  # their attempt so racing candidates don't hammer the CAS at the same
  # instant (the CAS still guarantees exactly one winner either way).
  defp attempt_acquire(state, expected_seq) do
    delay =
      if state.default_role == :primary do
        0
      else
        :rand.uniform(state.acquire_jitter_max_ms)
      end

    if delay == 0 do
      do_acquire(state, expected_seq)
    else
      Process.send_after(self(), {:acquire, expected_seq}, delay)
      {:noreply, state}
    end
  end

  defp do_acquire(state, expected_seq) do
    {result, state} = write_lease(state, expected_seq)

    case result do
      {:ok, new_seq} ->
        {:noreply, promote(state, new_seq)}

      {:error, reason} ->
        Logger.debug("[LeaderElection:#{state.service}] acquire failed: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  defp promote(state, seq) do
    Logger.warning(
      "[LeaderElection:#{state.service}] #{state.node_name} acquired lease (fencing rev #{seq})"
    )

    state = apply_role(%{state | lease_revision: seq})

    if state.is_leader do
      # Kick (or keep) the heartbeat loop — it's the mixed-version bridge.
      Process.send_after(self(), :publish_heartbeat, 500)
    end

    state
  end

  defp demote(state) do
    Logger.warning(
      "[LeaderElection:#{state.service}] #{state.node_name} lost lease (holder changed)"
    )

    # The stewardship the counter described has ended: whoever holds the lease now
    # answers for it.
    apply_role(%{state | lease_revision: nil, renew_failures: 0})
  end

  # Renew failed: re-read the lease and demote only if a fresh foreign lease
  # is confirmed. If we can't read (outage), keep leadership and retry.
  #
  # The re-read is also where a stale CAS revision heals. A rejected write means
  # the store is at some other sequence — and if the record still names us, that
  # sequence is not a rival's, it is simply the one we must CAS against next.
  # Keeping the old `lease_revision` here made every later renew fail the same
  # way, forever: live 2026-10-19, six bots logging `wrong last sequence` on
  # every tick (gtd, identity, companion, llm, para, skills) while still believing
  # they were primary. Adopt whatever the store actually holds, in every branch
  # that reaches a record: the next tick can then write.
  defp confirm_or_keep(state) do
    {read, state} = read_lease(state)

    case read do
      {:ok, lease, seq} ->
        now_wall_ms = System.system_time(:millisecond)
        ours? = lease["holder"] == state.node_name
        foreign_fresh? = not ours? and lease_fresh?(lease, now_wall_ms, state.lease_ttl_ms)

        cond do
          foreign_fresh? ->
            {:noreply, demote(state)}

          seq == state.lease_revision ->
            {:noreply, state}

          true ->
            Logger.info(
              "[LeaderElection:#{state.service}] adopting store sequence #{inspect(seq)} " <>
                "(renew failed, lease still ours: #{inspect(ours?)})"
            )

            {:noreply, %{state | lease_revision: seq}}
        end

      {:error, :no_lease} ->
        # The record is gone (bucket reset / stream recreated). CAS from 0 —
        # keeping a revision from a record that no longer exists is the same
        # permanent loop.
        {:noreply, %{state | lease_revision: nil}}

      {:error, {:corrupt_lease, seq}} ->
        # A record that will not decode is not a rival and cannot be renewed
        # against: it is unknown, and unknown has one safe move — write a fresh
        # record. Say it first; the silent branch here is what made 2026-12-10's
        # outage opaque (fourteen minutes of "wrong last sequence", nobody told).
        heal_corrupt_lease(state, seq)

      {:error, reason} ->
        Logger.warning(
          "[LeaderElection:#{state.service}] lease re-read failed: #{reason_text(reason)} — " <>
            "holding revision #{inspect(state.lease_revision)} with no way to heal it"
        )

        {:noreply, state}
    end
  end

  # The ladder, measured on a real broker 2026-12-11:
  #   * a tombstone (KV DEL) keeps the subject's sequence — `Expected-Last-Subject-Sequence: 0`
  #     is REJECTED after a delete (`wrong last sequence: 69`);
  #   * a write fenced on the tombstone's sequence is accepted.
  # So: delete the undecodable message fenced on ITS sequence, then write fenced on
  # the tombstone's. Both fences come from the store, not from a rejection's text.
  defp heal_corrupt_lease(%{heal_enabled: false} = state, seq) do
    Logger.warning(
      "[LeaderElection:#{state.service}] lease re-read failed: corrupt_lease — " <>
        "holding revision #{inspect(state.lease_revision)} with no way to heal it " <>
        "(healing disabled; undecodable record at sequence #{seq})"
    )

    {:noreply, state}
  end

  defp heal_corrupt_lease(state, seq) do
    attempts = state.heal_attempts + 1

    Logger.warning(
      "[LeaderElection:#{state.service}] lease re-read failed: corrupt_lease — " <>
        "holding revision #{inspect(state.lease_revision)}; " <>
        "heal attempt #{attempts}/#{@heal_max_attempts} (undecodable record at sequence #{seq})"
    )

    if attempts > @heal_max_attempts do
      Logger.error(
        "[LeaderElection:#{state.service}] lease heal GAVE UP after #{@heal_max_attempts} " <>
          "attempts: the record at sequence #{seq} cannot be decoded and cannot be " <>
          "replaced. This node keeps revision #{inspect(state.lease_revision)} and " <>
          "cannot renew it; the record needs an operator (kv-put #{state.kv_bucket} " <>
          "#{state.kv_bucket} #{state.service} '<json>')."
      )

      {:noreply, %{state | heal_attempts: attempts, heal_gave_up: true}}
    else
      do_heal(state, seq, attempts)
    end
  end

  defp do_heal(state, seq, attempts) do
    case lease_delete(state, seq) do
      {:ok, tombstone_seq} ->
        {result, state} = write_lease(state, tombstone_seq)

        case result do
          {:ok, new_seq} ->
            Logger.warning(
              "[LeaderElection:#{state.service}] lease HEALED: deleted the undecodable " <>
                "record at sequence #{seq} and wrote a fresh lease at #{new_seq}"
            )

            # The record is now one we wrote ourselves, so it is provably decodable:
            # clear the read fault, or a healed node advertises a corruption that no
            # longer exists (the same lie as not reporting it at all).
            {:noreply,
             %{
               state
               | lease_revision: new_seq,
                 heal_attempts: 0,
                 heal_gave_up: false,
                 lease_last_read: :ok,
                 lease_last_read_error: nil,
                 lease_last_read_at: now_iso()
             }}

          {:error, reason} ->
            Logger.warning(
              "[LeaderElection:#{state.service}] lease heal attempt #{attempts}/" <>
                "#{@heal_max_attempts}: deleted the undecodable record at #{seq} but the " <>
                "fresh write failed: #{inspect(reason)}"
            )

            {:noreply, %{state | heal_attempts: attempts}}
        end

      {:error, reason} ->
        Logger.warning(
          "[LeaderElection:#{state.service}] lease heal attempt #{attempts}/" <>
            "#{@heal_max_attempts}: could not delete the undecodable record at " <>
            "#{seq}: #{inspect(reason)}"
        )

        {:noreply, %{state | heal_attempts: attempts}}
    end
  end

  # A KV delete is a publish the store records as a tombstone, so it needs the same
  # fence a write does. Returns the tombstone's sequence.
  defp lease_delete(state, expected_seq) do
    headers = [
      {"KV-Operation", "DEL"},
      {"Nats-Expected-Last-Subject-Sequence", Integer.to_string(expected_seq)}
    ]

    case Gnat.request(state.conn, lease_subject(state), "",
           headers: headers,
           receive_timeout: 5_000
         ) do
      {:ok, body} -> parse_lease_ack(body)
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, r -> {:error, r}
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Lease observability
  # ───────────────────────────────────────────────────────────────────────────

  # Every lease read and write records what it saw. The wrappers exist so a call
  # site cannot read the lease without leaving a trace: a record that cannot be
  # decoded must show up in health, not be retried in silence (2026-12-10).
  defp read_lease(state) do
    result = lease_read(state)
    {result, note_read(state, result)}
  end

  defp write_lease(state, expected_seq) do
    result = lease_write(state, expected_seq)
    {result, note_write(state, result)}
  end

  defp note_read(state, {:ok, lease, _seq}) do
    %{
      state
      | lease_holder: lease["holder"],
        lease_last_read_at: now_iso(),
        lease_last_read_error: nil,
        lease_last_read: :ok
    }
  end

  defp note_read(state, {:error, :no_lease}) do
    # The bucket answered and holds no record for this service: a real read, and
    # the store is honest about it. Not an error.
    %{
      state
      | lease_holder: nil,
        lease_last_read_at: now_iso(),
        lease_last_read_error: nil,
        lease_last_read: :ok
    }
  end

  defp note_read(state, {:error, reason}) do
    %{
      state
      | lease_last_read_at: now_iso(),
        lease_last_read_error: reason_text(reason),
        lease_last_read: {:error, normalize_reason(reason)}
    }
  end

  defp normalize_reason({:corrupt_lease, _seq}), do: :corrupt_lease
  defp normalize_reason(reason), do: reason

  defp note_write(state, {:ok, _seq}) do
    # A successful renewal ends any wedge, and re-arms the alarm for the next one.
    state = clear_wedge(state)

    # A write we won names us in the record: that is the holder, measured.
    %{
      state
      | renew_failures: 0,
        lease_last_ok_at: now_iso(),
        lease_last_read_error: nil,
        lease_holder: state.node_name
    }
  end

  defp note_write(state, {:error, _reason}) do
    # Only stewardship counts. A standby that lost an acquisition race is not
    # failing to renew anything, and a counter that never clears would report a
    # permanent `degraded` for a single lost race — the health door would then be
    # wrong in the other direction.
    if state.lease_revision do
      %{state | renew_failures: state.renew_failures + 1}
    else
      state
    end
  end

  defp reason_text(:corrupt_lease), do: "corrupt_lease"
  defp reason_text({:corrupt_lease, _seq}), do: "corrupt_lease"
  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(reason), do: inspect(reason)

  defp now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()

  @doc """
  What the lease machinery actually measured, as `%{verdict: v, reason: r}`.

  `:not_applicable` in heartbeat mode (there is no KV lease to read), `:degraded`
  when the last read failed or a renewal is failing, `:ok` otherwise. `reason`
  names the field that decided the verdict, because a health check may only report
  what it measured — and must say which measurement.

  A degraded lease is not automatically a lost role: a primary that cannot read its
  own lease is still serving today's reads, and demoting on an unreadable record is
  the bug this reports rather than repeats.

  `lease.last_read_at` stays `nil` on a primary that has never had to read: it renews
  by writing, and the holder it reports is the one its own successful CAS named. A
  standby reads every tick and reports the holder it saw.
  """
  def lease_health(%{mode: mode}) when mode != :kv do
    %{verdict: :not_applicable, reason: "mode: #{inspect(mode)}"}
  end

  def lease_health(state) do
    cond do
      state.lease_last_read_error != nil ->
        %{
          verdict: :degraded,
          reason: "lease_last_read_error: #{state.lease_last_read_error}"
        }

      state.renew_failures > 0 ->
        %{verdict: :degraded, reason: "renew_failures: #{state.renew_failures}"}

      true ->
        %{verdict: :ok, reason: "renew_failures: 0"}
    end
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Wedge detection
  # ───────────────────────────────────────────────────────────────────────────

  # Three identical rejections in a row is the clearest "this node is stuck" signal
  # the fleet produces, and until 2026-12-10 it produced no page: gtd retried a
  # revision it could never CAS against for fourteen minutes and the wedge was found
  # because a human asked why it was quiet.
  #
  # One page per wedge, not per rejection: `wedge_paged_seq` remembers the sequence
  # already escalated, and a successful renewal clears the wedge and re-arms, so a
  # *second* wedge pages again.
  defp note_rejection(state, store_seq) do
    state =
      if state.wedge_seq == store_seq do
        %{state | wedge_rejections: state.wedge_rejections + 1}
      else
        %{
          state
          | wedge_seq: store_seq,
            wedge_rejections: 1,
            wedge_since: now_iso(),
            wedge_paged_seq: nil
        }
      end

    if state.wedge_rejections >= @wedge_threshold and state.wedge_paged_seq != store_seq do
      page_wedge(%{state | wedge_paged_seq: store_seq})
    else
      state
    end
  end

  defp page_wedge(state) do
    payload = %{
      "service" => state.service,
      "node" => state.node_name,
      "stuck_sequence" => state.wedge_seq,
      "local_revision" => state.lease_revision,
      "rejections" => state.wedge_rejections,
      "wedge_since" => state.wedge_since,
      "last_ok_at" => state.lease_last_ok_at,
      "ts" => now_iso()
    }

    Logger.error(
      "[LeaderElection:#{state.service}] lease WEDGED behind store sequence " <>
        "#{state.wedge_seq} for #{state.wedge_rejections} renewals " <>
        "(local revision #{inspect(state.lease_revision)}, last success #{state.lease_last_ok_at})"
    )

    state.publish.("bot.#{state.service}.leader.wedged", payload)
    state.publish.("notification.route.request", wedge_notification(payload))

    state
  end

  # The four facts I had to reconstruct by hand at 23:10 on 2026-12-10: which
  # service, the sequence it is stuck behind, the revision it believes it holds, and
  # when it last succeeded — so "it is quiet" arrives with a diagnosis attached.
  defp wedge_notification(payload) do
    %{
      "event_id" => Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
      "triggered_by" => "leader_election",
      "source" => "leader_election",
      "timestamp" => payload["ts"],
      "category" => "infrastructure",
      "urgency" => "high",
      # The four facts machine-readable as well as readable: a pager that had to parse
      # the sentence below would be the second place this diagnosis is computed.
      "service" => payload["service"],
      "node" => payload["node"],
      "stuck_sequence" => payload["stuck_sequence"],
      "local_revision" => payload["local_revision"],
      "last_ok_at" => payload["last_ok_at"],
      "rejections" => payload["rejections"],
      "title" =>
        "#{payload["service"]} lease wedged behind sequence #{payload["stuck_sequence"]}",
      "text" =>
        "#{payload["service"]} on #{payload["node"]} cannot renew its leader lease: " <>
          "#{payload["rejections"]} renewals rejected behind store sequence " <>
          "#{payload["stuck_sequence"]}, local revision " <>
          "#{inspect(payload["local_revision"])}, last successful renewal " <>
          "#{payload["last_ok_at"] || "never"}.",
      "body" =>
        "Stuck sequence: #{payload["stuck_sequence"]}; local revision: " <>
          "#{inspect(payload["local_revision"])}; last success: #{payload["last_ok_at"] || "never"}"
    }
  end

  defp clear_wedge(state) do
    %{
      state
      | wedge_seq: nil,
        wedge_rejections: 0,
        wedge_since: nil,
        wedge_paged_seq: nil
    }
  end

  defp lease_read(state) do
    case lease_get_message(state.conn, state.kv_bucket, lease_subject(state)) do
      {:ok, %{data: data, seq: seq}} ->
        case Jason.decode(data) do
          {:ok, lease} -> {:ok, lease, seq}
          # The sequence is the fence the heal needs: deleting WITHOUT it could
          # remove a valid record written a millisecond ago.
          _ -> {:error, {:corrupt_lease, seq}}
        end

      {:error, :no_lease} ->
        {:error, :no_lease}

      {:error, reason} ->
        # Stream.get_message returns error structs for "no message found" —
        # normalize the common shapes to :no_lease, else propagate.
        if no_message?(reason) do
          {:error, :no_lease}
        else
          {:error, reason}
        end
    end
  end

  defp no_message?(%{response: %{"description" => desc}}) when is_binary(desc),
    do: String.contains?(desc, "No Message")

  defp no_message?(%{response: %{"code" => 404}}), do: true
  defp no_message?(reason) when is_binary(reason), do: String.contains?(reason, "No Message")
  defp no_message?(_), do: false

  # CAS-write the lease with `Nats-Expected-Last-Subject-Sequence`. The server
  # rejects the write if anyone else published since `expected_seq` — that is
  # the whole consensus primitive. Returns {:ok, new_seq} | {:error, reason}.
  defp lease_write(state, expected_seq) do
    payload =
      Jason.encode!(%{
        "holder" => state.node_name,
        "service" => state.service,
        "renewed_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "expires_at" =>
          DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), state.lease_ttl_ms, :millisecond))
      })

    headers = [
      {"Nats-Expected-Last-Subject-Sequence", Integer.to_string(expected_seq || 0)}
    ]

    case Gnat.request(state.conn, lease_subject(state), payload,
           headers: headers,
           receive_timeout: 5_000
         ) do
      {:ok, body} -> parse_lease_ack(body)
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, r -> {:error, r}
  end

  # This gnat version's request/4 returns the full message map; older shapes return
  # the raw body string. Normalize both into {:ok, seq} | {:error, {:cas_rejected, err}}.
  defp parse_lease_ack(body) do
    raw = if is_map(body), do: Map.get(body, :body, body), else: body

    case Jason.decode(raw) do
      {:ok, %{"error" => err}} -> {:error, {:cas_rejected, err}}
      {:ok, %{"seq" => seq}} -> {:ok, seq}
      _ -> {:error, {:unexpected_lease_ack, raw}}
    end
  end

  # Connection fetch: a test hook (pid or module answering :get_connection)
  # or the army Connection by default.
  defp fetch_conn_server(%{connection_server: cs}) when is_pid(cs), do: cs

  defp fetch_conn_server(%{connection_server: cs}) when is_atom(cs) do
    if Process.whereis(cs), do: cs, else: :not_started
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Mixed-version gate
  # ───────────────────────────────────────────────────────────────────────────

  # A heartbeat that is fresh AND was published by a node other than the
  # lease holder suggests an old-runtime primary (heartbeat-only) that may
  # still be alive. With no lease at all, any fresh heartbeat counts. Our
  # own heartbeats (echoed during a brief prior leadership) don't count.
  defp old_primary_maybe_alive?(state, lease_holder) do
    hb = state.last_heartbeat_node

    heartbeat_fresh?(state) and
      not is_nil(hb) and hb != lease_holder and hb != state.node_name
  end

  defp heartbeat_fresh?(state) do
    System.monotonic_time(:millisecond) - state.last_heartbeat_ms <
      state.heartbeat_timeout_ms
  end

  defp decode_heartbeat_node(body) do
    case Jason.decode(body) do
      {:ok, %{"node" => node}} -> node
      _ -> nil
    end
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Role computation & transitions
  # ───────────────────────────────────────────────────────────────────────────

  defp compute_role(state) do
    cond do
      state.forced_node == state.node_name -> :primary
      not is_nil(state.forced_node) -> :standby
      state.mode == :kv -> lease_role(state)
      state.default_role == :primary -> :primary
      promote_after_hysteresis?(state) -> :primary
      true -> :standby
    end
  end

  # In KV mode the lease (held = lease_revision present) is the ONLY source
  # of leadership; default_role is an acquisition-order bias, not a grant.
  defp lease_role(%{lease_revision: revision}) when not is_nil(revision), do: :primary
  defp lease_role(_), do: :standby

  defp promote_after_hysteresis?(state) do
    heartbeat_stale?(state) and state.stale_checks >= @stale_checks_required
  end

  defp heartbeat_stale?(state) do
    System.monotonic_time(:millisecond) - state.last_heartbeat_ms >
      state.heartbeat_timeout_ms
  end

  # `role/1` is a cache read, so it can never queue behind a lease request. Written
  # only when the applied role changes (the abandoned 2026-12-11 attempt refreshed it
  # from the lease tick and defeated force override: the tick's opinion overwrote a
  # forced role). Keyed by the owning pid so a dead election answers `:unknown`
  # instead of a stale role.
  defp cache_role(state) do
    :persistent_term.put(
      {__MODULE__, state.service},
      {self(), role_atom(state.is_leader == true)}
    )
  end

  defp apply_role(state) do
    new_is_leader = compute_role(state) == :primary

    if new_is_leader != state.is_leader do
      new_state = %{state | is_leader: new_is_leader}

      Logger.warning(
        "[LeaderElection:#{state.service}] #{state.node_name} transitioning to #{role_atom(new_is_leader)}"
      )

      publish_event(new_state, "role_change")
      schedule_reannounce(new_state)
      cache_role(new_state)
      run_on_role_change(new_state.on_role_change, role_atom(new_is_leader), 0, new_state)
    else
      state
    end
  end

  defp role_atom(true), do: :primary
  defp role_atom(false), do: :standby

  defp schedule_reannounce(state) do
    Enum.each(state.reannounce_ms, fn delay ->
      Process.send_after(self(), :reannounce_role, delay)
    end)
  end

  defp publish_event(state, reason) do
    Publisher.publish(events_subject(state.service), %{
      "node" => state.node_name,
      "service" => state.service,
      "role" => role_atom(state.is_leader == true),
      "reason" => reason,
      "ts" => DateTime.to_iso8601(DateTime.utc_now())
    })
  end

  # Callback delivery is resilient: the target process may still be starting
  # up. Retry up to 3 times instead of delaying the role computation itself.
  defp run_on_role_change(callback, role, attempt, state) do
    result =
      try do
        {module, function, extra_args} = callback
        apply(module, function, extra_args ++ [role])
      rescue
        error ->
          Logger.error("[LeaderElection] on_role_change callback failed: #{inspect(error)}")
          {:error, :callback_raised}
      end

    case result do
      {:error, :callback_raised} when attempt < 3 ->
        Logger.warning(
          "[LeaderElection] retrying on_role_change (#{role}) in 500ms (attempt #{attempt + 1})"
        )

        Process.send_after(self(), {:retry_callback, role, attempt + 1}, 500)
        %{state | pending_callback: role}

      _ ->
        %{state | pending_callback: nil}
    end
  end
end
