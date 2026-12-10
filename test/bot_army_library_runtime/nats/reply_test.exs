defmodule BotArmyLibraryRuntime.NATS.ReplyTest do
  @moduledoc """
  The three answers of a door that performs a write.

  The rule these tests hold: `ok: true` may only be reached through an artifact read back
  from the store, or through `ok/1` for a read. A door that declined, that cannot evidence
  the write, or that is only repeating a model's sentence must not answer `ok: true`.
  """

  use ExUnit.Case, async: true

  alias BotArmyLibraryRuntime.NATS.Reply

  defp decode(body), do: Jason.decode!(body)

  describe "applied/2" do
    test "carries the artifact read back from the store" do
      body =
        Reply.applied(%{"id" => "task-1", "field" => "status", "value" => "done"})
        |> decode()

      assert body["ok"] == true
      assert body["data"]["applied"] == true

      assert body["data"]["artifact"] == %{
               "id" => "task-1",
               "field" => "status",
               "value" => "done"
             }

      assert body["schema_version"] == "1.0"
    end

    test "accepts an atom id, because the store hands back maps with either key type" do
      body = Reply.applied(%{id: "task-1", value: "done"}) |> decode()
      assert body["data"]["artifact"]["value"] == "done"
    end

    test "merges extra fields the caller needs (already: true on a repeat)" do
      body = Reply.applied(%{"id" => "task-1"}, data: %{"already" => true}) |> decode()
      assert body["data"]["already"] == true
      assert body["data"]["applied"] == true
    end

    test "refuses an empty artifact" do
      assert_raise ArgumentError, ~r/empty artifact/, fn -> Reply.applied(%{}) end
    end

    test "refuses an artifact that names no row" do
      assert_raise ArgumentError, ~r/names the row/, fn ->
        Reply.applied(%{"status" => "done"})
      end
    end

    test "refuses a nil artifact instead of encoding ok with no evidence" do
      assert_raise ArgumentError, fn -> Reply.applied(nil) end
    end

    test "refuses the verdict a model asserted" do
      # The exact body the intelligence door produced on 2026-12-10 for a delete it had
      # not performed. No `id`, so `applied/2` will not carry it.
      asserted = %{
        "status" => "success",
        "deleted_task_id" => "eab30cb4",
        "message" => "Task successfully deleted."
      }

      assert_raise ArgumentError, ~r/names the row/, fn -> Reply.applied(asserted) end
    end
  end

  describe "not_applied/2" do
    test "a confirmation request is not ok: true" do
      body =
        Reply.not_applied("confirm",
          reason: "Delete task abc — this action is irreversible.",
          code: :confirm_required,
          data: %{"confirm_token" => "tok-1"}
        )
        |> decode()

      refute body["ok"]
      assert body["code"] == "confirm_required"
      assert body["data"]["applied"] == false
      assert body["data"]["needs"] == "confirm"
      assert body["data"]["confirm_token"] == "tok-1"
      assert body["error"] =~ "irreversible"
    end

    test "names what is missing when the reason is not supplied" do
      body = Reply.not_applied("read_back") |> decode()
      refute body["ok"]
      assert body["code"] == "not_applied"
      assert body["data"]["needs"] == "read_back"
      assert body["error"] =~ "read_back"
    end

    test "accepts a list of needs and reads it as a sentence" do
      body = Reply.not_applied(["task_id", "project_id"]) |> decode()
      assert body["error"] =~ "task_id, project_id"
    end
  end

  describe "unverified/2" do
    test "carries the assertion but no ok" do
      body =
        Reply.unverified(%{"status" => "success", "message" => "Task successfully deleted."})
        |> decode()

      refute body["ok"]
      assert body["code"] == "unverified"
      assert body["data"]["applied"] == false
      assert body["data"]["asserted"]["message"] == "Task successfully deleted."
    end
  end

  describe "the shapes stay apart" do
    test "three answers, three different bodies — a caller cannot confuse them" do
      applied = Reply.applied(%{"id" => "task-1"}) |> decode()
      declined = Reply.not_applied("confirm") |> decode()
      unverified = Reply.unverified(%{"message" => "done"}) |> decode()

      assert applied["ok"] == true and applied["data"]["applied"] == true
      assert declined["ok"] == false and declined["data"]["applied"] == false
      assert unverified["ok"] == false and unverified["data"]["applied"] == false

      # Only the performed write carries an artifact.
      assert Map.has_key?(applied["data"], "artifact")
      refute Map.has_key?(declined["data"], "artifact")
      refute Map.has_key?(unverified["data"], "artifact")
    end
  end
end
