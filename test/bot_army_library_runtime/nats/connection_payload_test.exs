defmodule BotArmyLibraryRuntime.NATS.ConnectionPayloadTest do
  use ExUnit.Case, async: true

  @moduletag :nats

  alias BotArmyLibraryRuntime.NATS.Connection

  # A NATS server closes the whole connection on a publish over its max_payload, and every
  # request in flight dies with it. These pin that `publish/4` refuses such a message before
  # it reaches the socket, against the limit the server announced.

  defmodule FakeGnat do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def handle_call(:server_info, _from, %{max_payload: max} = state),
      do: {:reply, %{max_payload: max}, state}

    def handle_call({:pub, topic, message, opts}, _from, %{test: test} = state) do
      send(test, {:pub, topic, byte_size(message), opts})
      {:reply, :ok, state}
    end
  end

  # The library records the server's limit when it starts a real Gnat connection; a stand-in
  # has no such record, so the tests write it the same way the library does.
  defp conn(max_payload) do
    pid = start_supervised!({FakeGnat, %{test: self(), max_payload: max_payload}})
    :persistent_term.put({Connection, :max_payload, pid}, max_payload)
    pid
  end

  test "the budget is 90% of the max_payload the server announced" do
    assert Connection.payload_budget(conn(2_000)) == 1_800
  end

  test "an oversize message is refused with its size and budget, and never reaches the socket" do
    c = conn(2_000)

    assert {:error, {:payload_too_large, size, 1_800}} =
             Connection.publish(c, "bridge.reply", String.duplicate("x", 2_500))

    assert size == byte_size("bridge.reply") + 2_500
    refute_received {:pub, _, _, _}
  end

  test "a message under budget is published" do
    c = conn(2_000)
    assert :ok = Connection.publish(c, "t", String.duplicate("x", 1_000))
    assert_received {:pub, "t", 1_000, _}
  end

  test "the subject and headers count toward the budget, not only the body" do
    c = conn(2_000)
    body = String.duplicate("x", 1_790)

    assert :ok = Connection.publish(c, "t", body)

    headers = [{"traceparent", String.duplicate("a", 40)}]

    assert {:error, {:payload_too_large, _, 1_800}} =
             Connection.publish(c, "t", body, headers: headers)

    assert Connection.frame_size("t", body, headers) > 1_800
  end

  test "exactly the budget is allowed, one byte more is not" do
    c = conn(2_000)
    subject = "t"
    exact = String.duplicate("x", 1_800 - byte_size(subject))

    assert :ok = Connection.publish(c, subject, exact)

    assert {:error, {:payload_too_large, 1_801, 1_800}} =
             Connection.publish(c, subject, exact <> "x")
  end

  test "an explicit max_payload overrides the server's and is not passed on to the socket" do
    c = conn(1_000_000)

    assert {:error, {:payload_too_large, _, 900}} =
             Connection.publish(c, "t", String.duplicate("x", 950), max_payload: 1_000)

    assert :ok = Connection.publish(c, "t", "small", max_payload: 1_000, reply_to: "me")
    assert_received {:pub, "t", 5, opts}
    assert opts == [reply_to: "me"]
  end

  test "the budget never sends the connection a message: a stand-in gets the 1 MiB default" do
    {:ok, stand_in} = Agent.start_link(fn -> :untouched end)

    assert Connection.payload_budget(stand_in) == trunc(1_048_576 * 0.9)
    assert Agent.get(stand_in, & &1) == :untouched
    assert Process.alive?(stand_in)
  end

  test "a connection that cannot say falls back to the 1 MiB default" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}

    assert Connection.payload_budget(pid) == trunc(1_048_576 * 0.9)
  end

  test "a dead connection is still reported as not connected, before any size check" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}

    assert {:error, :not_connected} =
             Connection.publish(pid, "t", String.duplicate("x", 5_000_000))
  end
end
