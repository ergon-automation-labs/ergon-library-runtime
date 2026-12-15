defmodule BotArmyLibraryRuntime.NATS.RemoteCluster do
  @moduledoc """
  Ask a subject on another node's broker, and close the link when you are done.

  Air and mini run separate NATS clusters. A bot that must reach a subject on the
  *other* node cannot use its own `Connection` — that link is the local cluster — so
  it opens a second, short-lived one. `bot_army_companion` needed exactly this for
  `para.fs.write`, whose writer lives on air's broker.

  Three things this module exists to get right, all of them learned from the one
  call site that did this by hand:

  * **The port is a parameter, never a literal in a handler.** That call site had
    `Gnat.start_link(host: air_host, port: 4222)` and a comment pointing at the
    pillar. A literal in a handler is a second, unguarded way into a broker: the
    test-run guard in `Connection` never runs, and a test that exercises the
    fallback publishes to production.
  * **The link is closed on every path, including a timeout.** `Gnat.close/1` does
    not exist — the function is `Gnat.stop/1` — so that fallback raised
    `UndefinedFunctionError` *after* sending its request whenever it fired, turning
    "PARA did not answer" into a crash in the caller.
  * **A refused broker is an error, not a substitution.** `Connection` may fall back
    to the idle test broker because it owns a bot's whole link lifetime; here there
    is no sensible substitute host, so a test run asking for the fleet broker gets
    `{:error, :fleet_broker_in_test}` and no connection at all.

  Returns `{:ok, body}` with the reply payload as a binary, or `{:error, reason}`.
  Nothing is decoded: the caller knows its subject's contract.
  """

  require Logger

  alias BotArmyLibraryRuntime.NATS.BrokerGuard

  @default_timeout 5_000

  @doc """
  Request `subject` on `host:port`, then close the connection.

  ## Options

    * `:receive_timeout` — how long to wait for a reply (default #{@default_timeout}ms)
    * `:connect_timeout` — how long to wait for the handshake (same default)
    * `:transport` — a module with `start/1`, `request/4` and `stop/1`; defaults to
      `#{inspect(__MODULE__.GnatTransport)}`. Injected in tests so the guard and the
      close are asserted without a broker.
  """
  def request(host, port, subject, payload, opts \\ []) do
    if BrokerGuard.refuses?([{host, port}]) do
      Logger.warning(
        "[NATS] a test build may not open a link to #{host}:#{port} for #{subject} — " <>
          "refusing the request. #{BrokerGuard.escape_hatch_hint()}"
      )

      {:error, :fleet_broker_in_test}
    else
      do_request(host, port, subject, payload, opts)
    end
  end

  defp do_request(host, port, subject, payload, opts) do
    transport = Keyword.get(opts, :transport, GnatTransport)
    timeout = Keyword.get(opts, :receive_timeout, @default_timeout)
    connect_timeout = Keyword.get(opts, :connect_timeout, @default_timeout)

    case connect(transport, %{host: host, port: port, no_responders: true}, connect_timeout) do
      {:ok, conn} ->
        try do
          case transport.request(conn, subject, payload, receive_timeout: timeout) do
            {:ok, message} -> {:ok, message.body}
            {:error, reason} -> {:error, reason}
          end
        after
          close(transport, conn)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp connect(transport, settings, timeout) do
    # The starter is a socket connect; it can raise (a bad host argument) as easily as
    # it can refuse. Catching inside the task keeps a bad address a value the caller
    # can print, instead of an EXIT that takes the handler down with it.
    task =
      Task.async(fn ->
        try do
          transport.start(settings)
        catch
          kind, reason -> {:error, {:connect_exit, {kind, reason}}}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, conn}} -> {:ok, conn}
      {:ok, {:error, reason}} -> {:error, reason}
      {:exit, reason} -> {:error, {:connect_exit, reason}}
      nil -> {:error, :connect_timeout}
    end
  end

  # A reply may already be in hand, so failing to close must not turn a good answer
  # into an error. It is logged, and the link is left to its owner (its supervisor,
  # or the process it is linked to).
  defp close(transport, conn) do
    transport.stop(conn)
    :ok
  catch
    :exit, reason ->
      Logger.debug("[NATS] remote link did not close cleanly: #{inspect(reason)}")
      :error
  end

  defmodule GnatTransport do
    @moduledoc """
    The real Gnat functions, behind the seam `RemoteCluster` tests inject.

    Note `stop/1`, not `close/1`: `Gnat.close/1` has never existed, and a call site
    that guessed at it crashed the caller instead of returning "PARA did not answer".
    """

    def start(settings), do: Gnat.start_link(settings)

    def request(conn, subject, payload, opts), do: Gnat.request(conn, subject, payload, opts)

    def stop(conn), do: Gnat.stop(conn)
  end
end
