defmodule BotArmyLibraryRuntime.Registry do
  @moduledoc """
  In-memory service discovery registry for the Bot Army ecosystem.

  Maintains a registry of all active bots and their available NATS subjects,
  enabling service discovery and capability introspection.

  Bots register themselves on startup via `register/2`, providing:
  - Bot name
  - Version
  - List of subjects with metadata (type, description, timeout)

  The registry responds to NATS queries:
  - `bot_army.registry.bots.list` - List all registered bots
  - `bot_army.registry.bot.get` - Get details for a specific bot
  - `bot_army.registry.subjects.list` - List all known subjects and provider counts
  - `bot_army.registry.subject.providers.get` - Get providers for a specific subject

  Detects offline bots via periodic heartbeat checks and cleans up stale entries.
  """

  use GenServer

  alias BotArmyLibraryRuntime.NATS.Connection
  alias BotArmyLibraryRuntime.NATS.Reply
  require Logger

  @heartbeat_interval_ms 30_000
  @heartbeat_timeout_ms 5_000
  @stale_threshold_ms 40_000
  # Re-announce locally-registered bots on this cadence. One-shot presence
  # broadcasts race the registry's delayed NATS subscription (init schedules
  # :setup_nats 100ms after start) and bots without a consumer-level renewal
  # loop (scaffolds — P10 auditor fleet; para losing its leader race) were
  # evicted by the 40s sweep before any verifier could see them.
  @presence_rebroadcast_ms 20_000
  @registry_queue_group "bot_army.registry.query.responders"
  @registry_presence_subject "bot_army.registry.presence"

  # Presence is liveness, not an event log: the sweep tolerates 40s of silence
  # and the re-announce cadence is 20s, so anything published inside a few
  # seconds of the last announce is pure chatter. This floor is what keeps a
  # caller-side register loop from becoming a bus-wide flood — see
  # announce_presence/3 for the 2026-10-19 measurement that motivated it.
  @presence_min_interval_ms 5_000

  # A bot's @subjects lists what it answers, not what it sends — the registry is
  # one-sided because of that (18 publish declarations against 662 request_reply,
  # measured 2026-12-06). No listener can be asked to declare a sender's side, so
  # the sender's side is declared by the code that does the sending: this module
  # publishes the presence heartbeat, therefore it declares the publish.
  @presence_publish %{
    subject: @registry_presence_subject,
    type: :publish,
    description: "Registry heartbeat: this bot publishes its presence here"
  }

  # ───────────────────────────────────────────────────────────────────────────
  # Capability API
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  Find bots that provide a given capability.

  Returns `{:ok, [bot_names]}` or `{:ok, []}` if none found.
  """
  def find_by_capability(capability_name) when is_binary(capability_name) do
    GenServer.call(__MODULE__, {:find_by_capability, capability_name}, 5000)
  end

  @doc """
  List all registered capabilities and which bots provide them.

  Returns `{:ok, %{capability => [bot_names]}}`
  """
  def list_capabilities do
    GenServer.call(__MODULE__, :list_capabilities, 5000)
  end

  @doc """
  Find the best bot to handle a given intent.

  Uses capability matching, falling back to subject name matching.
  Returns `{:ok, bot_name}` or `{:error, :no_provider}`.
  """
  def find_target_for_intent(intent) when is_binary(intent) do
    GenServer.call(__MODULE__, {:find_target_for_intent, intent}, 5000)
  end

  # ============================================================================
  # Public API
  # ============================================================================

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @doc """
  Register a bot with its subjects.

  subjects should be a list of maps:
  ```
  [
    %{subject: "gtd.task.create", type: :request_reply, description: "Create task", timeout_ms: 5000},
    %{subject: "gtd.task.list", type: :request_reply, description: "List tasks", timeout_ms: 5000}
  ]
  ```

  deployment_status can be: "deployed", "experimental", "disabled", "archived"
  """
  @spec register(binary(), list()) :: :ok
  def register(bot_name, subjects) when is_binary(bot_name) and is_list(subjects) do
    GenServer.cast(__MODULE__, {:register, bot_name, subjects, nil, nil, nil})
  end

  @spec register(binary(), list(), binary()) :: :ok
  def register(bot_name, subjects, version)
      when is_binary(bot_name) and is_list(subjects) do
    GenServer.cast(__MODULE__, {:register, bot_name, subjects, version, nil, nil})
  end

  @spec register(binary(), list(), binary(), binary()) :: :ok
  def register(bot_name, subjects, version, deployment_status)
      when is_binary(bot_name) and is_list(subjects) do
    GenServer.cast(__MODULE__, {:register, bot_name, subjects, version, deployment_status, nil})
  end

  @spec register(binary(), list(), binary(), binary(), binary()) :: :ok
  def register(bot_name, subjects, version, deployment_status, category)
      when is_binary(bot_name) and is_list(subjects) do
    GenServer.cast(
      __MODULE__,
      {:register, bot_name, subjects, version, deployment_status, category, nil, nil}
    )
  end

  @spec register(binary(), list(), binary(), binary(), binary(), binary()) :: :ok
  def register(bot_name, subjects, version, deployment_status, category, machine_name)
      when is_binary(bot_name) and is_list(subjects) do
    GenServer.cast(
      __MODULE__,
      {:register, bot_name, subjects, version, deployment_status, category, machine_name, nil}
    )
  end

  @spec register(binary(), list(), binary(), binary(), binary(), binary(), binary()) :: :ok
  def register(bot_name, subjects, version, deployment_status, category, machine_name, log_path)
      when is_binary(bot_name) and is_list(subjects) do
    GenServer.cast(
      __MODULE__,
      {:register, bot_name, subjects, version, deployment_status, category, machine_name,
       log_path}
    )
  end

  @doc """
  Deregister a bot from the registry.
  """
  def deregister(bot_name) when is_binary(bot_name) do
    GenServer.cast(__MODULE__, {:deregister, bot_name})
  end

  @doc """
  Get all registered bots.
  Returns: {:ok, [bot_entries]} or {:error, reason}
  """
  def list_bots(filter \\ nil) do
    GenServer.call(__MODULE__, {:list_bots, filter})
  end

  @doc """
  Get details for a specific bot.
  Returns: {:ok, bot_entry} or {:error, :not_found}
  """
  def get_bot(bot_name) when is_binary(bot_name) do
    GenServer.call(__MODULE__, {:get_bot, bot_name})
  end

  @doc """
  List all known subjects across registered bots.
  Returns: {:ok, [subject_entries]}
  """
  def list_subjects(filter \\ nil) do
    GenServer.call(__MODULE__, {:list_subjects, filter})
  end

  @doc """
  Get all providers for a subject.
  Returns: {:ok, subject_entry} or {:error, :not_found}
  """
  def get_subject_providers(subject) when is_binary(subject) do
    GenServer.call(__MODULE__, {:get_subject_providers, subject})
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(_opts) do
    Logger.info("[Registry] Starting service discovery registry")

    # Intervals/thresholds are app-env overridable (same defaults) so tests can
    # shrink them and exercise the sweep/rebroadcast timing directly instead of
    # waiting 30-40s (the old stale-sweep test was a stub for exactly this
    # reason, which is how the presence echo-flip eviction bug hid until it
    # ate fitness/chore in the core-full fleet).
    heartbeat_interval_ms =
      Application.get_env(
        :bot_army_library_runtime,
        :registry_heartbeat_interval_ms,
        @heartbeat_interval_ms
      )

    presence_rebroadcast_ms =
      Application.get_env(
        :bot_army_library_runtime,
        :registry_presence_rebroadcast_ms,
        @presence_rebroadcast_ms
      )

    stale_threshold_ms =
      Application.get_env(
        :bot_army_library_runtime,
        :registry_stale_threshold_ms,
        @stale_threshold_ms
      )

    presence_min_interval_ms =
      Application.get_env(
        :bot_army_library_runtime,
        :registry_presence_min_interval_ms,
        @presence_min_interval_ms
      )

    # Subscribe to connection status so a dead Gnat pid is dropped rather than
    # reused (the {:nats, :disconnected}/{:nats, :connected} handlers below are
    # dead code without this). Observed live 2026-10-01: publishing presence
    # through the just-died pid terminated the Registry itself.
    Connection.subscribe_to_status()

    # Subscribe to registry query endpoints
    Process.send_after(self(), :setup_nats, 100)
    Process.send_after(self(), :heartbeat, heartbeat_interval_ms)
    Process.send_after(self(), :presence_rebroadcast, presence_rebroadcast_ms)

    state = %{
      bots: %{},
      capabilities: %{},
      nats_subscriptions: [],
      connection: nil,
      heartbeat_interval_ms: heartbeat_interval_ms,
      presence_rebroadcast_ms: presence_rebroadcast_ms,
      presence_min_interval_ms: presence_min_interval_ms,
      stale_threshold_ms: stale_threshold_ms,
      # Presence announce throttle bookkeeping (bot_name => monotonic ms of the
      # last announce, and the {version, subjects} we announced with).
      last_announced_ms: %{},
      last_announced_fingerprint: %{},
      announce_count: 0
    }

    {:ok, state}
  end

  @impl true
  def handle_info(:setup_nats, state) do
    case Process.whereis(Connection) do
      nil ->
        Logger.warning("[Registry] NATS connection process not started yet, retrying")
        Process.send_after(self(), :setup_nats, 1000)
        {:noreply, state}

      _ ->
        case GenServer.call(Connection, :get_connection, @heartbeat_timeout_ms) do
          {:ok, conn} ->
            Logger.info("[Registry] Connected to NATS, setting up query endpoints")

            subs =
              [
                "bot_army.registry.bots.list",
                "bot_army.registry.bot.get",
                "bot_army.registry.subjects.list",
                "bot_army.registry.subject.providers.get",
                "bot_army.registry.capabilities.list",
                "conv.registry.capabilities.find",
                "conv.registry.conversation.target",
                @registry_presence_subject
              ]
              |> Enum.map(fn subject ->
                subscribe_opts =
                  if subject == @registry_presence_subject do
                    []
                  else
                    [queue_group: @registry_queue_group]
                  end

                case Gnat.sub(conn, self(), subject, subscribe_opts) do
                  {:ok, sub} ->
                    Logger.info(
                      "[Registry] Subscribed to #{subject}#{queue_group_suffix(subject)}"
                    )

                    sub

                  {:error, reason} ->
                    Logger.error(
                      "[Registry] Failed to subscribe to #{subject}: #{inspect(reason)}"
                    )

                    nil
                end
              end)
              |> Enum.filter(&(not is_nil(&1)))

            {:noreply, %{state | connection: conn, nats_subscriptions: subs}}

          {:error, reason} ->
            Logger.warning("[Registry] NATS not ready, retrying in 1s: #{inspect(reason)}")
            Process.send_after(self(), :setup_nats, 1000)
            {:noreply, state}
        end
    end
  end

  @impl true
  def handle_info(:heartbeat, state) do
    # Perform heartbeat checks to detect offline bots
    now = System.monotonic_time(:millisecond)
    threshold = now - state.stale_threshold_ms

    cleaned_bots =
      state.bots
      |> Enum.reject(fn {_name, entry} ->
        # LOCAL entries are never evicted by the stale sweep. Under big-fleet
        # load a registry GenServer can stall past 40s (scheduler pressure,
        # GC, NATS hiccup); if the sweep dropped the local entry, the
        # presence_rebroadcast loop (which iterates state.bots) would never
        # re-announce it and the bot stayed offline until its container
        # restarted — the systemic version of para's 9cc29be eviction (P10
        # phase-04: fitness/chore missing from bots.list in the 23-bot
        # core-full combo, RERUN15 2026-09-08). When this GenServer resumes,
        # the next rebroadcast tick renews the timestamp and re-announces to
        # the fleet, so liveness self-heals.
        stale? = entry.last_heartbeat_monotonic_ms < threshold and not entry[:local?]

        if stale? do
          Logger.info("[Registry] Bot #{entry.name} offline (no heartbeat for 40s)")
        end

        stale?
      end)
      |> Enum.into(%{})

    # Schedule next heartbeat
    Process.send_after(self(), :heartbeat, state.heartbeat_interval_ms)

    {:noreply, %{state | bots: cleaned_bots}}
  end

  @impl true
  def handle_info(:presence_rebroadcast, state) do
    now_unix_ms = System.system_time(:millisecond)

    # Re-announce locally-registered bots so any central registry keeps them
    # past the stale sweep, and renew this node's own entries directly (the
    # NATS round-trip may be missed — the subscription race above).
    state =
      Enum.reduce(state.bots, state, fn {name, entry}, acc ->
        if entry[:local?] do
          renew_local_entry(acc, name, now_unix_ms)
          announce_presence(acc, name, now_unix_ms)
        else
          acc
        end
      end)

    Process.send_after(self(), :presence_rebroadcast, state.presence_rebroadcast_ms)
    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    if msg.topic == @registry_presence_subject do
      handle_presence_message(msg, state)
    else
      handle_nats_query(msg, state)
    end
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    Logger.warning("[Registry] NATS disconnected")
    {:noreply, %{state | connection: nil, nats_subscriptions: []}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Logger.info("[Registry] NATS reconnected, re-subscribing to endpoints")
    Process.send_after(self(), :setup_nats, 100)
    {:noreply, state}
  end

  @impl true
  def handle_cast({:register, bot_name, subjects, version, deployment_status}, state) do
    # Backward-compatible 5-element cast (pre-category)
    handle_cast({:register, bot_name, subjects, version, deployment_status, nil}, state)
  end

  @impl true
  def handle_cast({:register, bot_name, subjects, version, deployment_status, category}, state) do
    handle_cast(
      {:register, bot_name, subjects, version, deployment_status, category, nil, nil},
      state
    )
  end

  @impl true
  def handle_cast(
        {:register, bot_name, subjects, version, deployment_status, category, machine_name,
         log_path},
        state
      ) do
    now_unix_ms = System.system_time(:millisecond)
    resolved_version = version || "unknown"
    resolved_status = deployment_status || "deployed"
    resolved_category = category || infer_category(bot_name)
    resolved_machine = machine_name || System.get_env("BOT_NODE") || "unknown"

    resolved_log_path =
      log_path || System.get_env("BOT_LOG_PATH") || "/var/log/bot_army/#{bot_name}.log"

    state =
      upsert_bot_entry(
        state,
        bot_name,
        subjects,
        resolved_version,
        resolved_status,
        resolved_category,
        resolved_machine,
        resolved_log_path,
        now_unix_ms
      )

    state = mark_local_entry(state, bot_name)

    entry = Map.fetch!(state.bots, bot_name)

    state = announce_presence(state, bot_name, now_unix_ms)

    # 2026-09-08: demoted to debug — the 20s presence re-announce (33458ac) made
    # this fire ~4.3k times/day/bot; the announce itself is still info-worthy only
    # on first registration, repeats are churn. Flip back to info if debugging
    # presence races.
    Logger.debug(
      "[Registry] Bot registered: #{bot_name} v#{resolved_version} (#{resolved_status}) category=#{resolved_category} machine=#{resolved_machine} with #{length(entry.subjects)} subjects"
    )

    {:noreply, state}
  end

  @impl true
  def handle_cast({:deregister, bot_name}, state) do
    updated_bots = Map.delete(state.bots, bot_name)

    # Rebuild capability index
    capabilities = build_capability_index(%{state | bots: updated_bots})

    Logger.info("[Registry] Bot deregistered: #{bot_name}")

    {:noreply,
     %{
       state
       | bots: updated_bots,
         capabilities: capabilities,
         last_announced_ms: Map.delete(state.last_announced_ms, bot_name),
         last_announced_fingerprint: Map.delete(state.last_announced_fingerprint, bot_name)
     }}
  end

  @impl true
  def handle_call({:list_bots, filter}, _from, state) do
    bots =
      state.bots
      |> Map.values()
      |> Enum.map(&format_bot_entry/1)
      |> filter_bots(filter)

    {:reply, {:ok, bots}, state}
  end

  @impl true
  def handle_call({:get_bot, bot_name}, _from, state) do
    case Map.get(state.bots, bot_name) do
      nil ->
        {:reply, {:error, :not_found}, state}

      entry ->
        {:reply, {:ok, format_bot_entry(entry)}, state}
    end
  end

  @impl true
  def handle_call({:list_subjects, _filter}, _from, state) do
    subjects =
      state.bots
      |> subject_index()
      |> Enum.map(fn {subject, providers} ->
        format_subject_discovery(subject, providers)
      end)
      |> Enum.sort_by(& &1["subject"])

    {:reply, {:ok, subjects}, state}
  end

  @impl true
  def handle_call({:get_subject_providers, subject}, _from, state) do
    providers = state.bots |> subject_index() |> Map.get(subject, [])

    case providers do
      [] ->
        {:reply, {:error, :not_found}, state}

      _ ->
        {:reply, {:ok, format_subject_discovery(subject, providers)}, state}
    end
  end

  @impl true
  def handle_call({:find_by_capability, capability_name}, _from, state) do
    bots =
      state.capabilities
      |> Map.get(capability_name, [])
      |> Enum.sort()

    {:reply, {:ok, bots}, state}
  end

  @impl true
  def handle_call(:list_capabilities, _from, state) do
    {:reply, {:ok, state.capabilities}, state}
  end

  @impl true
  def handle_call({:find_target_for_intent, intent}, _from, state) do
    # First try direct capability match
    capability_key = intent_to_capability(intent)

    result =
      case Map.get(state.capabilities, capability_key) do
        [bot_name | _] ->
          {:ok, bot_name}

        _ ->
          # Fall back to subject name matching
          state.bots
          |> Map.values()
          |> Enum.find_value(fn entry ->
            matching_subject =
              Enum.find(entry.subjects, fn s ->
                String.contains?(s.subject, intent) or
                  String.contains?(s.subject, intent_to_subject_pattern(intent))
              end)

            if matching_subject, do: {:ok, entry.name}, else: nil
          end)
      end

    {:reply, result || {:error, :no_provider}, state}
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp handle_nats_query(%{topic: topic, reply_to: reply_to, body: body}, state)
       when not is_nil(reply_to) do
    response =
      case topic do
        "bot_army.registry.bots.list" ->
          handle_bots_list_query(state)

        "bot_army.registry.bot.get" ->
          handle_bot_get_query(body, state)

        "bot_army.registry.subjects.list" ->
          handle_subjects_list_query(state)

        "bot_army.registry.subject.providers.get" ->
          handle_subject_providers_query(body, state)

        "bot_army.registry.capabilities.list" ->
          handle_capabilities_list_query(state)

        "conv.registry.capabilities.find" ->
          handle_capabilities_find_query(body, state)

        "conv.registry.conversation.target" ->
          handle_conversation_target_query(body, state)

        _ ->
          Reply.error("Unknown registry subject: #{topic}", :unknown_subject)
      end

    if state.connection && Process.alive?(state.connection) do
      case Connection.reply(state.connection, reply_to, response) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("[Registry] Failed to publish query response: #{inspect(reason)}")
      end
    end

    {:noreply, state}
  end

  defp handle_nats_query(_msg, state) do
    {:noreply, state}
  end

  defp handle_presence_message(%{body: body}, state) do
    case Jason.decode(body) do
      {:ok, %{"bot_name" => bot_name, "subjects" => subjects} = payload}
      when is_binary(bot_name) and is_list(subjects) ->
        version = Map.get(payload, "version", "unknown")
        deployment_status = Map.get(payload, "deployment_status", "deployed")
        category = Map.get(payload, "category", nil)
        heartbeat_at = Map.get(payload, "heartbeat_at", System.system_time(:millisecond))

        state =
          if local_entry?(state, bot_name) do
            # Presence refreshes liveness; it does not rewrite identity.
            renew_local_entry(state, bot_name, heartbeat_at)
          else
            upsert_bot_entry(
              state,
              bot_name,
              subjects,
              version,
              deployment_status,
              category,
              heartbeat_at
            )
            |> maybe_mark_remote(bot_name)
          end

        {:noreply, state}

      # A beat with no catalogue: the publisher said only that it is alive.
      # Honouring it for an entry we already hold keeps that bot in the fleet
      # view; it can never invent one, because identity comes from a catalogue
      # announce. This clause is what lets a later publisher stop shipping every
      # subject record on every tick without evicting peers that have not
      # upgraded yet — the fleet runs 50 different live library versions, so the
      # consumer has to learn tolerance before any producer can rely on it.
      {:ok, %{"bot_name" => bot_name} = payload} when is_binary(bot_name) ->
        heartbeat_at = Map.get(payload, "heartbeat_at", System.system_time(:millisecond))

        state =
          if Map.has_key?(state.bots, bot_name) do
            renew_local_entry(state, bot_name, heartbeat_at)
          else
            state
          end

        {:noreply, state}

      {:ok, _} ->
        {:noreply, state}

      {:error, reason} ->
        Logger.debug("[Registry] Ignoring invalid presence payload: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  defp handle_bots_list_query(state) do
    bots = state.bots |> Map.values() |> Enum.map(&format_bot_entry/1)

    Reply.ok(%{
      "bots" => bots,
      "count" => length(bots),
      "responder" => responder_identity()
    })
  end

  defp handle_bot_get_query(body, state) do
    try do
      case Jason.decode(body) do
        {:ok, params} ->
          bot_name = params["bot_name"] || params["name"]

          if is_nil(bot_name) do
            Reply.error(
              "bot_name or name parameter required",
              :missing_parameter
            )
          else
            case Map.get(state.bots, bot_name) do
              nil ->
                Reply.error("Bot not found: #{bot_name}", :not_found)

              entry ->
                Reply.ok(%{
                  "bot" => format_bot_entry(entry),
                  "responder" => responder_identity()
                })
            end
          end

        {:error, _reason} ->
          Reply.error("Invalid JSON in request body", :invalid_request)
      end
    rescue
      e ->
        Reply.error(
          "Error processing request: #{inspect(e)}",
          :processing_error
        )
    end
  end

  defp handle_subjects_list_query(state) do
    subjects =
      state.bots
      |> subject_index()
      |> Enum.map(fn {subject, providers} ->
        format_subject_discovery(subject, providers)
      end)
      |> Enum.sort_by(& &1["subject"])

    Reply.ok(%{
      "subjects" => subjects,
      "count" => length(subjects),
      "responder" => responder_identity()
    })
  end

  defp handle_subject_providers_query(body, state) do
    try do
      case Jason.decode(body) do
        {:ok, params} ->
          subject = params["subject"]

          if is_nil(subject) do
            Reply.error("subject parameter required", :missing_parameter)
          else
            providers = state.bots |> subject_index() |> Map.get(subject, [])

            case providers do
              [] ->
                Reply.error("Subject not found: #{subject}", :not_found)

              _ ->
                discovery = format_subject_discovery(subject, providers)

                Reply.ok(%{
                  "subject" => discovery,
                  "responder" => responder_identity()
                })
            end
          end

        {:error, _reason} ->
          Reply.error("Invalid JSON in request body", :invalid_request)
      end
    rescue
      e ->
        Reply.error(
          "Error processing request: #{inspect(e)}",
          :processing_error
        )
    end
  end

  # Infer bot category from name heuristics when not explicitly provided.
  defp infer_category(name) do
    n = String.downcase(name)

    cond do
      String.contains?(n, "bridge") or String.contains?(n, "webhook") or
        String.contains?(n, "proxy") or
        String.contains?(n, "surface") or String.contains?(n, "discord") or
        String.contains?(n, "slack") or String.contains?(n, "telegram") ->
        "bridge"

      String.contains?(n, "router") or String.contains?(n, "broker") or
        String.contains?(n, "dispatcher") or String.contains?(n, "scheduler") or
          String.contains?(n, "orchestrator") ->
        "service"

      String.contains?(n, "backup") or String.contains?(n, "cache") or
        String.contains?(n, "runtime") or String.contains?(n, "core") or
        String.contains?(n, "registry") or String.contains?(n, "factory") ->
        "infra"

      String.contains?(n, "graphify") or String.contains?(n, "llm") or
        String.contains?(n, "synapse") or String.contains?(n, "skills") ->
        "utility"

      true ->
        "bot"
    end
  end

  defp format_bot_entry(entry) do
    %{
      "name" => entry.name,
      "version" => Map.get(entry, :version, "unknown"),
      "deployment_status" => Map.get(entry, :deployment_status, "deployed"),
      "category" => Map.get(entry, :category, "bot"),
      "machine_name" => Map.get(entry, :machine_name, "unknown"),
      "log_path" => Map.get(entry, :log_path, "/var/log/bot_army/#{entry.name}.log"),
      "registered_at" =>
        entry.registered_at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      "last_heartbeat" =>
        entry.last_heartbeat_at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      "subject_count" => length(entry.subjects),
      "subjects" => Enum.map(entry.subjects, &format_subject/1)
    }
  end

  @doc false
  # The presence payload the rest of the fleet reads. Pure so the declaring side
  # is testable without a broker, like presence_announce_due?/3.
  #
  # `:catalog` carries the descriptions; `:beat` does not. The fleet announces
  # its whole subject catalogue every presence tick, and every bot subscribes to
  # that subject, so the payload shape is the largest single term in bus traffic.
  # Measured 2026-12-17: 56 bots, 284 announces per minute, 864 KB encoded, of
  # which `description` alone was 330 KB (38%) — against 5,070 subject records
  # whose descriptions had not changed since the previous announce.
  def presence_payload(bot_name, subjects, version, heartbeat_at_unix_ms, mode \\ :catalog) do
    %{
      "bot_name" => bot_name,
      "version" => version,
      "subjects" =>
        subjects |> declaring_presence_publish() |> Enum.map(&format_subject(&1, mode)),
      "heartbeat_at" => heartbeat_at_unix_ms
    }
  end

  # Only this module knows the bot publishes presence, so only this module can
  # say so. A bot that already declares it keeps its own wording.
  defp declaring_presence_publish(subjects) do
    if Enum.any?(subjects, &(subject_name(&1) == @registry_presence_subject)) do
      subjects
    else
      [@presence_publish | subjects]
    end
  end

  defp subject_name(subject) when is_map(subject),
    do: Map.get(subject, :subject) || Map.get(subject, "subject")

  defp subject_name(subject) when is_binary(subject), do: subject
  defp subject_name(_), do: nil

  # Two shapes, and the difference is measured. `:catalog` is the full record a
  # bot owes its peers when its declarations change. `:beat` is the same record
  # without the `description` prose. Every consumer back to the oldest running
  # library (0.14.31, `normalize_subject_record/1`) defaults a missing
  # description to "", so a beat is a strictly smaller message that still
  # carries everything a caller decides on: subject, type, timeout, required
  # fields, capabilities, schema. Only the human sentence is missing, and it is
  # static between deploys.
  defp format_subject(subject), do: format_subject(subject, :catalog)

  defp format_subject(subject, _mode) when not is_map(subject), do: subject

  defp format_subject(subject, mode) do
    base = %{
      "subject" => subject.subject,
      "type" => Atom.to_string(subject.type),
      "description" => Map.get(subject, :description, ""),
      "timeout_ms" => Map.get(subject, :timeout_ms, 5000)
    }

    base = if mode == :beat, do: Map.delete(base, "description"), else: base

    base =
      if Map.get(subject, :capabilities) do
        Map.put(base, "capabilities", subject.capabilities)
      else
        base
      end

    base =
      if Map.get(subject, :schema) do
        Map.put(base, "schema", subject.schema)
      else
        base
      end

    base =
      if Map.get(subject, :conversation_support) do
        Map.put(base, "conversation_support", subject.conversation_support)
      else
        base
      end

    # Present only when the bot declared it: an absent key means "this bot does not
    # advertise", while `[]` means "this door needs nothing", and the two are not the
    # same answer for a caller deciding whether to ask.
    case Map.get(subject, :required) do
      nil -> base
      fields -> Map.put(base, "required", fields)
    end
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Capability Index
  # ───────────────────────────────────────────────────────────────────────────

  defp build_capability_index(state) do
    state.bots
    |> Map.values()
    |> Enum.reduce(%{}, fn bot_entry, acc ->
      bot_caps =
        bot_entry.subjects
        |> Enum.flat_map(fn subject ->
          Map.get(subject, :capabilities, [])
        end)

      Enum.reduce(bot_caps, acc, fn cap, inner_acc ->
        Map.update(inner_acc, cap, [bot_entry.name], &(&1 ++ [bot_entry.name]))
      end)
    end)
  end

  defp handle_capabilities_find_query(body, state) do
    try do
      case Jason.decode(body) do
        {:ok, params} ->
          capability = params["capability"]

          if is_nil(capability) do
            Reply.error(
              "capability parameter required",
              :missing_parameter
            )
          else
            bots = Map.get(state.capabilities, capability, [])

            Reply.ok(%{
              "capability" => capability,
              "providers" => Enum.sort(bots),
              "count" => length(bots)
            })
          end

        {:error, _reason} ->
          Reply.error("Invalid JSON in request body", :invalid_request)
      end
    rescue
      e ->
        Reply.error(
          "Error processing request: #{inspect(e)}",
          :processing_error
        )
    end
  end

  defp handle_conversation_target_query(body, state) do
    try do
      case Jason.decode(body) do
        {:ok, params} ->
          intent = params["intent"]

          if is_nil(intent) do
            Reply.error("intent parameter required", :missing_parameter)
          else
            capability_key = intent_to_capability(intent)

            target =
              case Map.get(state.capabilities, capability_key) do
                [bot_name | _] ->
                  %{"bot_name" => bot_name, "matched_by" => "capability"}

                _ ->
                  # Fall back to subject matching
                  state.bots
                  |> Map.values()
                  |> Enum.find_value(fn entry ->
                    matching =
                      Enum.find(entry.subjects, fn s ->
                        String.contains?(s.subject, intent) or
                          String.contains?(s.subject, intent_to_subject_pattern(intent))
                      end)

                    if matching,
                      do: %{
                        "bot_name" => entry.name,
                        "matched_by" => "subject",
                        "subject" => matching.subject
                      },
                      else: nil
                  end)
              end

            if target do
              Reply.ok(target)
            else
              Reply.error(
                "No provider found for intent: #{intent}",
                :no_provider
              )
            end
          end

        {:error, _reason} ->
          Reply.error("Invalid JSON in request body", :invalid_request)
      end
    rescue
      e ->
        Reply.error(
          "Error processing request: #{inspect(e)}",
          :processing_error
        )
    end
  end

  defp handle_capabilities_list_query(state) do
    caps =
      state.capabilities
      |> Enum.map(fn {capability, bot_names} ->
        %{
          "capability" => capability,
          "provider_count" => length(bot_names),
          "providers" => Enum.sort(bot_names)
        }
      end)
      |> Enum.sort_by(& &1["capability"])

    Reply.ok(%{
      "capabilities" => caps,
      "count" => length(caps),
      "responder" => responder_identity()
    })
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Intent mapping
  # ───────────────────────────────────────────────────────────────────────────

  @intent_mappings %{
    "get_task_count" => "task.query",
    "count_tasks" => "task.query",
    "list_tasks" => "task.query",
    "find_task" => "task.query",
    "search_tasks" => "task.query",
    "create_task" => "task.create",
    "add_task" => "task.create",
    "update_task" => "task.update",
    "complete_task" => "task.complete",
    "delete_task" => "task.delete",
    "defer_task" => "task.defer",
    "add_inbox_item" => "inbox.add",
    "create_project" => "project.create",
    "update_project" => "project.update",
    "list_projects" => "project.list",
    "summarize_text" => "llm.summarize",
    "summarize" => "llm.summarize",
    "classify_text" => "llm.classify",
    "classify" => "llm.classify",
    "ask_llm" => "llm.ask",
    "ask" => "llm.ask",
    "complete_prompt" => "llm.complete",
    "generate_embedding" => "llm.embed",
    "index_document" => "llm.rag.index",
    "search_documents" => "llm.rag.search",
    "analyze_image" => "llm.vision.analyze"
  }

  defp intent_to_capability(intent) do
    Map.get(@intent_mappings, intent, intent)
  end

  defp intent_to_subject_pattern(intent) do
    case intent_to_capability(intent) do
      "task." <> _ -> "task"
      "project." <> _ -> "project"
      "inbox." <> _ -> "inbox"
      "llm." <> _ -> "llm"
      other -> other
    end
  end

  defp filter_bots(bots, nil), do: bots

  defp filter_bots(bots, filter) when is_map(filter) do
    min_health = Map.get(filter, "min_health", 0.0)
    status_filter = Map.get(filter, "status")
    subjects_filter = Map.get(filter, "subjects")

    bots
    |> Enum.filter(fn bot ->
      health_score = Map.get(bot, :health_score, Map.get(bot, "health_score", 1.0))
      bot_status = Map.get(bot, :status, Map.get(bot, "health_status", "healthy"))

      health_ok = health_score >= min_health

      status_ok =
        case status_filter do
          nil -> true
          sf when is_binary(sf) -> bot_status == sf
          sf when is_list(sf) -> bot_status in sf
          _ -> true
        end

      subjects_ok =
        case subjects_filter do
          nil ->
            true

          sf when is_list(sf) ->
            bot_subjects = Map.get(bot, :subjects, []) |> Enum.map(& &1.subject)
            Enum.any?(sf, fn s -> s in bot_subjects end)

          _ ->
            true
        end

      health_ok and status_ok and subjects_ok
    end)
  end

  defp filter_bots(bots, _filter), do: bots

  defp subject_index(bots_map) do
    bots_map
    |> Map.values()
    |> Enum.reduce(%{}, fn bot_entry, acc ->
      Enum.reduce(bot_entry.subjects, acc, fn subject, subject_acc ->
        provider = %{
          "bot_name" => bot_entry.name,
          "type" => Atom.to_string(subject.type),
          "description" => Map.get(subject, :description, ""),
          "timeout_ms" => Map.get(subject, :timeout_ms, 5000)
        }

        provider =
          if Map.get(subject, :schema) do
            Map.put(provider, "schema", subject.schema)
          else
            provider
          end

        provider =
          case Map.get(subject, :required) do
            nil -> provider
            fields -> Map.put(provider, "required", fields)
          end

        Map.update(subject_acc, subject.subject, [provider], &[provider | &1])
      end)
    end)
  end

  defp format_subject_discovery(subject, providers) do
    %{
      "subject" => subject,
      "provider_count" => length(providers),
      "providers" => Enum.sort_by(providers, & &1["bot_name"])
    }
  end

  defp responder_identity do
    %{
      "node" => node() |> Atom.to_string(),
      "pid" => self() |> inspect()
    }
  end

  defp queue_group_suffix(subject) do
    if subject == @registry_presence_subject,
      do: "",
      else: " (queue_group=#{@registry_queue_group})"
  end

  # Presence payloads and some callers decode subjects as string-key maps; normalize
  # once at the storage boundary so list/format paths can assume atom keys.
  defp normalize_subject_record(subject) when is_binary(subject) do
    %{
      subject: subject,
      type: :subscribe,
      description: "",
      timeout_ms: 5000
    }
  end

  defp normalize_subject_record(subject) when is_map(subject) do
    subject_name = Map.get(subject, :subject) || Map.get(subject, "subject")
    type_raw = Map.get(subject, :type) || Map.get(subject, "type")
    description = Map.get(subject, :description) || Map.get(subject, "description") || ""
    timeout_ms = Map.get(subject, :timeout_ms) || Map.get(subject, "timeout_ms") || 5000

    base = %{
      subject: subject_name,
      type: normalize_subject_type(type_raw),
      description: description,
      timeout_ms: timeout_ms
    }

    base =
      case Map.get(subject, :capabilities) || Map.get(subject, "capabilities") do
        nil -> base
        caps -> Map.put(base, :capabilities, caps)
      end

    base =
      case Map.get(subject, :schema) || Map.get(subject, "schema") do
        nil -> base
        sch -> Map.put(base, :schema, sch)
      end

    base =
      case Map.get(subject, :conversation_support) || Map.get(subject, "conversation_support") do
        nil -> base
        cs -> Map.put(base, :conversation_support, cs)
      end

    # The fields a door refuses without. A bot puts them on the subject record it
    # registers; before this line they were dropped at the storage boundary, so the
    # `required:` contract a caller was told to read was never on the wire — the
    # adoption in `@requires` looked unproven because the registry had no key for it.
    case Map.get(subject, :required) || Map.get(subject, "required") do
      nil -> base
      [] -> Map.put(base, :required, [])
      fields when is_list(fields) -> Map.put(base, :required, fields)
      _other -> base
    end
  end

  defp normalize_subject_type(t) when is_atom(t), do: t

  defp normalize_subject_type(t) when is_binary(t) do
    case t do
      "request_reply" ->
        :request_reply

      "pub_sub" ->
        :pub_sub

      "subscribe" ->
        :subscribe

      _ ->
        try do
          String.to_existing_atom(t)
        rescue
          ArgumentError -> :request_reply
        end
    end
  end

  defp normalize_subject_type(_), do: :request_reply

  defp upsert_bot_entry(
         state,
         bot_name,
         subjects,
         version,
         deployment_status,
         category,
         heartbeat_at_unix_ms
       ) do
    upsert_bot_entry(
      state,
      bot_name,
      subjects,
      version,
      deployment_status,
      category,
      nil,
      nil,
      heartbeat_at_unix_ms
    )
  end

  defp upsert_bot_entry(
         state,
         bot_name,
         subjects,
         version,
         deployment_status,
         category,
         machine_name,
         log_path,
         heartbeat_at_unix_ms
       ) do
    now_monotonic = System.monotonic_time(:millisecond)
    existing_entry = Map.get(state.bots, bot_name)

    registered_at =
      if existing_entry, do: existing_entry.registered_at, else: heartbeat_at_unix_ms

    normalized_subjects = Enum.map(subjects, &normalize_subject_record/1)
    resolved_category = category || infer_category(bot_name)

    entry = %{
      name: bot_name,
      version: version || "unknown",
      deployment_status: deployment_status || "deployed",
      category: resolved_category,
      machine_name: machine_name || "unknown",
      log_path: log_path || "/var/log/bot_army/#{bot_name}.log",
      subjects: normalized_subjects,
      # Preserve the ownership flag on refresh: presence echoes (including a
      # bot's own broadcast loopback) must NOT reset a locally-owned entry to
      # remote, or the rebroadcast loop stops announcing it and the fleet-wide
      # view goes stale (P10 phase-04: fitness/chore evicted in core-full,
      # RERUN15-18).
      local?: if(existing_entry, do: Map.get(existing_entry, :local?, false), else: false),
      last_heartbeat_monotonic_ms: now_monotonic,
      last_heartbeat_at: heartbeat_at_unix_ms,
      registered_at: registered_at
    }

    bots = Map.put(state.bots, bot_name, entry)
    capabilities = build_capability_index(%{state | bots: bots})
    %{state | bots: bots, capabilities: capabilities}
  end

  # Entries created by the LOCAL register cast — the rebroadcast loop owns
  # these (remote presence arrivals are not re-announced by this node).
  defp mark_local_entry(state, bot_name) do
    case Map.get(state.bots, bot_name) do
      nil -> state
      entry -> %{state | bots: Map.put(state.bots, bot_name, Map.put(entry, :local?, true))}
    end
  end

  # A presence arrival must never flip a locally-owned entry to remote: the
  # presence subscription has no queue group, so a node receives its OWN
  # broadcasts back. Flipping on that echo stopped the rebroadcast loop for
  # the bot's own entry ("locally-registered" is what the loop re-announces),
  # which then went stale everywhere and was swept out of the fleet view —
  # bots vanished from bots.list ~90s after boot under load (P10 phase-04,
  # RERUN15-18: fitness/chore; systemic version of para's 9cc29be).
  # Remote entries (arrivals of genuinely other bots) still refresh normally.
  defp maybe_mark_remote(state, bot_name) do
    case Map.get(state.bots, bot_name) do
      %{local?: true} -> state
      _ -> mark_remote_entry(state, bot_name)
    end
  end

  defp mark_remote_entry(state, bot_name) do
    case Map.get(state.bots, bot_name) do
      nil -> state
      entry -> %{state | bots: Map.put(state.bots, bot_name, Map.put(entry, :local?, false))}
    end
  end

  # A bot registered on this node is the authority on its own identity, and a
  # presence broadcast is not authenticated: anyone who can publish one can
  # rewrite a bot's version, subjects and category. That rewrite then becomes
  # permanent, because the owning node's rebroadcast loop announces whatever
  # its entry currently holds — so one wrong claim outlives the process that
  # made it.
  #
  # Measured live 2026-12-13: github's 0.2.26 registration had been overwritten
  # by a 0.2.23 claim from an earlier deploy. Both beams contained only 0.2.26
  # (proved from the deployed LitT chunk) and both registries answered 0.2.23
  # for ~8h, while the heartbeat kept the record looking fresh. Publishing the
  # correct claim by hand flipped every subsequent announce back to 0.2.26
  # within one cadence — which is the loop this guard closes.
  defp local_entry?(state, bot_name) do
    case Map.get(state.bots, bot_name) do
      %{local?: true} -> true
      _ -> false
    end
  end

  defp renew_local_entry(state, bot_name, now_unix_ms) do
    case Map.get(state.bots, bot_name) do
      nil ->
        state

      entry ->
        now_monotonic = System.monotonic_time(:millisecond)

        entry = %{
          entry
          | last_heartbeat_monotonic_ms: now_monotonic,
            last_heartbeat_at: now_unix_ms
        }

        %{state | bots: Map.put(state.bots, bot_name, entry)}
    end
  end

  # Announce a bot's presence: a catalogue announce when the bot's version or
  # declarations changed, a smaller beat otherwise, and never faster than
  # `presence_min_interval_ms`.
  #
  # Two measurements, eight weeks apart, both pointing at this function.
  #
  # 2026-10-19: `bot_army.registry.presence` carried ~140 messages/s of ~2 KB
  # payload (~280 KB/s, 98% of all fleet traffic), 3-8 byte-identical copies of
  # a single `heartbeat_at`, and up to 24 distinct announces/s from one bot
  # whose own timers fire every 20 s. That is why the anti-storm floor exists.
  #
  # 2026-12-17: 56 bots, 284 announces/min, 5,070 subject records, 864 KB
  # encoded per minute, `description` alone 330 KB (38%) — and 94% of every
  # delivery on the bus was this subject fanned out to its 64 subscribers. The
  # floor alone could not fix that: 5 s is shorter than the 20 s rebroadcast, so
  # every tick published, and every publish carried prose that had not changed
  # since the last one. Hence the second rule — unchanged bots beat on the
  # rebroadcast cadence, and a beat carries no description. Liveness still has a
  # 2x margin (sweep 40 s, cadence 20 s).
  defp announce_presence(state, bot_name, now_unix_ms) do
    case Map.fetch(state.bots, bot_name) do
      {:ok, entry} ->
        now_mono = System.monotonic_time(:millisecond)
        fingerprint = {entry.version, Enum.map(entry.subjects, &subject_fingerprint/1)}
        last_ms = Map.get(state.last_announced_ms, bot_name)
        last_fingerprint = Map.get(state.last_announced_fingerprint, bot_name)
        changed? = last_fingerprint != fingerprint

        mode =
          presence_announce_mode(
            changed?,
            last_ms,
            now_mono,
            state.presence_min_interval_ms,
            state.presence_rebroadcast_ms
          )

        if mode do
          broadcast_presence(
            state,
            bot_name,
            entry.subjects,
            entry.version,
            now_unix_ms,
            mode
          )

          %{
            state
            | last_announced_ms: Map.put(state.last_announced_ms, bot_name, now_mono),
              last_announced_fingerprint:
                Map.put(state.last_announced_fingerprint, bot_name, fingerprint),
              announce_count: state.announce_count + 1
          }
        else
          state
        end

      :error ->
        state
    end
  end

  @doc false
  # Pure so the throttle is testable without a broker.
  def presence_announce_due?(nil, _now_ms, _min_interval_ms), do: true

  def presence_announce_due?(last_ms, now_ms, min_interval_ms) when is_integer(last_ms) do
    now_ms - last_ms >= min_interval_ms
  end

  @doc false
  # Which announce a tick owes, if any. Pure, like presence_announce_due?/3, so
  # the ladder can be checked without a broker.
  #
  #   * changed and past the anti-storm floor  -> :catalog (descriptions included)
  #   * unchanged and past the rebroadcast cadence -> :beat (no descriptions)
  #   * otherwise -> nil
  def presence_announce_mode(changed?, last_ms, now_ms, min_interval_ms, cadence_ms) do
    cond do
      changed? and presence_announce_due?(last_ms, now_ms, min_interval_ms) -> :catalog
      not changed? and presence_announce_due?(last_ms, now_ms, cadence_ms) -> :beat
      true -> nil
    end
  end

  defp subject_fingerprint(subject) when is_map(subject) do
    {Map.get(subject, :subject, Map.get(subject, "subject")),
     Map.get(subject, :type, Map.get(subject, "type"))}
  end

  defp subject_fingerprint(subject), do: subject

  # Process.alive?/1 rather than a bare state.connection check: a Gnat pid can
  defp broadcast_presence(state, bot_name, subjects, version, heartbeat_at_unix_ms, mode) do
    # die between the status broadcast and this cast being handled, and
    # Gnat.pub/3 on a dead pid raises an exit that would take the Registry down.
    if state.connection && Process.alive?(state.connection) do
      payload = presence_payload(bot_name, subjects, version, heartbeat_at_unix_ms, mode)

      case Jason.encode(payload) do
        {:ok, body} ->
          case Gnat.pub(state.connection, @registry_presence_subject, body) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning("[Registry] Failed to publish presence: #{inspect(reason)}")
          end

        {:error, reason} ->
          Logger.debug("[Registry] Failed to encode presence payload: #{inspect(reason)}")
      end
    end
  end
end
