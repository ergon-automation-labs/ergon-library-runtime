defmodule BotArmyLibraryRuntime.CorrelationSourceTest do
  use ExUnit.Case, async: false

  alias BotArmyLibraryRuntime.Correlation

  setup do
    previous = System.get_env("BOT_NAME")

    on_exit(fn ->
      if previous, do: System.put_env("BOT_NAME", previous), else: System.delete_env("BOT_NAME")
    end)

    :ok
  end

  test "an outgoing message names its bot and node, next to the correlation id" do
    System.put_env("BOT_NAME", "rss_polling")
    headers = Correlation.inject_into_headers([{"x", "1"}])

    assert {"x-correlation-id", _} = List.keyfind(headers, "x-correlation-id", 0)
    assert {"x-source-bot", "rss_polling"} = List.keyfind(headers, "x-source-bot", 0)
    # A BEAM that is not distributed is `nonode@nohost`, which names nothing: no header.
    if Node.alive?() do
      assert {"x-source-node", node} = List.keyfind(headers, "x-source-node", 0)
      assert node == Atom.to_string(node())
    else
      assert List.keyfind(headers, "x-source-node", 0) == nil
    end

    assert {"x", "1"} = List.keyfind(headers, "x", 0)
  end

  test "a bot with no name sends no bot header rather than a guess" do
    System.delete_env("BOT_NAME")
    headers = Correlation.inject_into_headers([])

    assert List.keyfind(headers, "x-source-bot", 0) == nil
    assert List.keyfind(headers, "x-correlation-id", 0) != nil
  end

  test "the sender is read back from a received message's headers" do
    headers = [
      {"x-correlation-id", "c"},
      {"x-source-bot", "briefing_bot"},
      {"x-source-node", "briefing_bot@abby-air"}
    ]

    assert Correlation.source_from_headers(headers) ==
             %{bot: "briefing_bot", node: "briefing_bot@abby-air"}

    assert Correlation.source_from_headers([]) == %{bot: nil, node: nil}
    assert Correlation.source_from_headers(nil) == %{bot: nil, node: nil}
  end
end
