defmodule BotArmyLibraryRuntime.NATS.RequirementsTest do
  use ExUnit.Case, async: false

  alias BotArmyLibraryRuntime.Correlation
  alias BotArmyLibraryRuntime.NATS.{Reply, Requirements}

  @table %{
    "spots.image.request" => ["scope", "prompt"],
    "spots.event.record" => ["tenant_id", "scope", "kind", "creative_id", "boundary_key"],
    "spots.image.status" => []
  }

  describe "missing/2" do
    test "names only what the request did not supply, in the table's order" do
      req = %{"tenant_id" => "t", "scope" => "dreams", "creative_id" => "c1"}

      assert Requirements.missing(req, @table["spots.event.record"]) == ["kind", "boundary_key"]
    end

    test "a blank value is a missing value, not a value" do
      for blank <- [nil, "", "   ", "\n\t", [], %{}] do
        assert Requirements.missing(%{"scope" => "dreams", "prompt" => blank}, [
                 "scope",
                 "prompt"
               ]) == ["prompt"]
      end
    end

    test "false and zero are values" do
      # `false` has caught this fleet before as a falsy field; it is present.
      assert Requirements.missing(%{"scope" => "s", "prompt" => false}, ["scope", "prompt"]) == []
      assert Requirements.missing(%{"scope" => "s", "prompt" => 0}, ["scope", "prompt"]) == []
    end

    test "a door that needs nothing is satisfied by an empty map" do
      assert Requirements.missing(%{}, @table["spots.image.status"]) == []
    end
  end

  describe "check/3" do
    test ":ok when every field is there" do
      assert Requirements.check(@table, "spots.image.request", %{
               "scope" => "dreams",
               "prompt" => "a lighthouse"
             }) == :ok
    end

    test "the full requirement list and the gap, so one sentence can state both" do
      assert {:missing, ["scope", "prompt"], ["prompt"]} =
               Requirements.check(@table, "spots.image.request", %{"scope" => "dreams"})
    end

    test "a subject the table does not name is refused, not waved through" do
      assert Requirements.check(@table, "spots.nope", %{"scope" => "dreams"}) == :unknown_subject
    end

    test "no requirements reads as satisfied, never as unknown" do
      assert Requirements.check(@table, "spots.image.status", %{}) == :ok
    end
  end

  describe "refuse/3 and the reply it builds" do
    test "one code, one sentence, the machine-readable gap, and the sender" do
      Correlation.remember([{"x-source-bot", "terrain"}, {"x-source-node", "terrain@air"}])

      decoded =
        "spots.image.request"
        |> Requirements.refuse(["scope", "prompt"], ["prompt"])
        |> Jason.decode!()

      assert decoded["ok"] == false
      assert decoded["code"] == "missing_fields"
      assert decoded["error"] == "spots.image.request needs scope, prompt; missing: prompt"
      assert decoded["missing"] == ["prompt"]
      assert decoded["origin"] == %{"bot" => "terrain", "node" => "terrain@air"}
    end

    test "a request with no source headers names an unnamed caller, it does not guess" do
      Correlation.remember([])

      decoded = Reply.error("no", :validation_error) |> Jason.decode!()

      assert decoded["origin"] == %{"bot" => nil, "node" => nil}
    end

    test "every error carries the origin, not just missing_fields" do
      Correlation.remember([{"x-source-bot", "bridge"}, {"x-source-node", "bridge@air"}])

      for code <- [:validation_error, :not_found, :internal, nil] do
        decoded = Reply.error("something", code) |> Jason.decode!()
        assert decoded["origin"] == %{"bot" => "bridge", "node" => "bridge@air"}
      end
    end

    test "the sender set for one message does not leak into the next" do
      Correlation.remember([{"x-source-bot", "terrain"}])
      Correlation.remember([])

      assert Correlation.source() == %{bot: nil, node: nil}
      assert Jason.decode!(Reply.error("no", :x))["origin"] == %{"bot" => nil, "node" => nil}
    end
  end

  describe "the sender headers the publisher writes" do
    test "source_from_headers reads back exactly what source_headers writes" do
      headers = Correlation.source_headers()
      written = Map.new(headers)

      assert Correlation.source_from_headers(headers ++ [{"x-correlation-id", "c1"}]) == %{
               bot: written["x-source-bot"],
               node: written["x-source-node"]
             }
    end

    test "a BOT_NAME in the environment is what the header carries" do
      previous = System.get_env("BOT_NAME")
      System.put_env("BOT_NAME", "terrain")

      try do
        assert {"x-source-bot", "terrain"} in Correlation.source_headers()
      after
        if previous, do: System.put_env("BOT_NAME", previous), else: System.delete_env("BOT_NAME")
      end
    end

    test "a bot that cannot name itself sends no header rather than a guess" do
      previous = System.get_env("BOT_NAME")
      System.delete_env("BOT_NAME")

      try do
        refute Enum.any?(Correlation.source_headers(), fn {k, _} -> k == "x-source-bot" end)
      after
        if previous, do: System.put_env("BOT_NAME", previous)
      end
    end
  end

  describe "the tracing wrapper records the sender for every consumer" do
    test "a message with source headers is remembered before the handler runs" do
      headers = [{"x-source-bot", "gtd"}, {"x-source-node", "gtd@mini"}]

      BotArmyLibraryRuntime.Tracing.with_consumer_span("gtd.task.get", headers, fn ->
        assert Correlation.source() == %{bot: "gtd", node: "gtd@mini"}
      end)
    end

    test "a message with no headers clears the previous sender" do
      Correlation.remember([{"x-source-bot", "gtd"}, {"x-source-node", "gtd@mini"}])

      BotArmyLibraryRuntime.Tracing.with_consumer_span("gtd.task.get", [], fn ->
        assert Correlation.source() == %{bot: nil, node: nil}
      end)
    end
  end
end
