defmodule BotArmyLibraryRuntime.NATS.ConnectionReplyTest do
  use ExUnit.Case, async: true

  @moduletag :nats

  alias BotArmyLibraryRuntime.NATS.Connection
  alias BotArmyLibraryRuntime.NATS.Reply

  # Measured 2026-12-17: bot_army_gtd answered a whole-corpus read over `Gnat.pub`, past
  # `publish/4`'s size guard, and the broker closed its connection with
  # `-ERR 'Maximum Payload Violation'` roughly every 30 minutes — taking every in-flight
  # request with it. `reply/4` is the door that keeps one door's oversized answer from
  # being the link's outage, and tells the caller in a frame that fits.

  defmodule FakeGnat do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def handle_call(:server_info, _from, %{max_payload: max} = state),
      do: {:reply, %{max_payload: max}, state}

    def handle_call({:pub, topic, message, _opts}, _from, %{test: test} = state) do
      send(test, {:pub, topic, IO.iodata_to_binary(message)})
      {:reply, :ok, state}
    end
  end

  # The library records the server's limit on a real connection; a stand-in has no such
  # record, so the tests write it the way the library does.
  defp conn(max_payload) do
    pid = start_supervised!({FakeGnat, %{test: self(), max_payload: max_payload}})
    :persistent_term.put({Connection, :max_payload, pid}, max_payload)
    pid
  end

  defp decode(body), do: Jason.decode!(body)

  test "a reply that fits is answered unchanged" do
    c = conn(2_000)
    body = Reply.ok(%{"tasks" => [1, 2, 3]})

    assert :ok = Connection.reply(c, "inbox.abc", body)
    assert_received {:pub, "inbox.abc", ^body}
    refute_received {:pub, _, _}
  end

  test "an oversized reply is refused, named, and replaced by a frame the caller can act on" do
    c = conn(2_000)
    oversized = String.duplicate("x", 5_000)

    assert {:error, {:payload_too_large, size, 1_800}} =
             Connection.reply(c, "inbox.abc", oversized)

    assert size == byte_size("inbox.abc") + 5_000

    # Exactly one frame reached the socket: the small error, not the corpus.
    assert_received {:pub, "inbox.abc", sent}
    assert byte_size(sent) < 1_800

    assert %{"ok" => false, "code" => "payload_too_large"} = decoded = decode(sent)

    # `bytes` is the frame that was refused, subject included: that is what the budget
    # bounds and what the broker would have measured.
    assert decoded["data"] == %{"bytes" => 5_009, "budget" => 1_800, "subject" => "inbox.abc"}
    assert decoded["error"] =~ "5009 byte frame"
    assert decoded["error"] =~ "refused instead of closing the connection"
  end

  test "the refusal names the answer, not some other door's" do
    assert %{"data" => %{"subject" => "gtd.task.list"}} =
             "gtd.task.list" |> then(&Reply.too_large(2_000_000, 943_718, &1)) |> decode()
  end

  test "the caller learns the size it asked for and the budget it may have" do
    assert %{
             "ok" => false,
             "code" => "payload_too_large",
             "data" => %{"bytes" => 2_000_000, "budget" => 943_718}
           } = Reply.too_large(2_000_000, 943_718, "t") |> decode()
  end

  test "a dead connection refuses without raising, and says so" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}

    assert {:error, :not_connected} =
             Connection.reply(pid, "inbox.abc", String.duplicate("x", 5_000))
  end

  test "an explicit limit applies to the reply and to its refusal alike" do
    c = conn(10_000_000)
    oversized = String.duplicate("x", 950)

    assert {:error, {:payload_too_large, _, 900}} =
             Connection.reply(c, "t", oversized, max_payload: 1_000)

    # The stand-in for the caller must fit the same 900 byte budget, subject included.
    assert_received {:pub, "t", sent}
    assert Connection.frame_size("t", sent, nil) <= 900
    assert %{"code" => "payload_too_large"} = decode(sent)
  end
end
