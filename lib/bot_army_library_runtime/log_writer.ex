defmodule BotArmyLibraryRuntime.LogWriter do
  @moduledoc """
  Asynchronous log writer that offloads File I/O from the Logger process.
  Prevents "logging death spirals" where slow disk I/O blocks the BEAM.
  """

  use GenServer

  # Max mailbox size before we start dropping logs to prevent OOM.
  @max_mailbox_size 10_000

  def start_link(opts) do
    case Process.whereis(__MODULE__) do
      nil ->
        GenServer.start_link(__MODULE__, opts, name: __MODULE__)

      pid ->
        {:ok, pid}
    end
  end

  @impl true
  def init(opts) do
    {:ok, opts}
  end

  @impl true
  def handle_cast({:write, path, line}, state) do
    # To prevent OOM during I/O stalls, drop logs if the mailbox is too full.
    if Process.info(self(), :message_queue_len) < @max_mailbox_size do
      try do
        File.write(path, line, [:append])
      rescue
        e ->
          # We cannot log errors to the logger here, as that might cause a loop.
          # We write to stderr as a last resort.
          IO.puts("LogWriter Error: #{inspect(e)}")
      end
    end

    {:noreply, state}
  end
end
