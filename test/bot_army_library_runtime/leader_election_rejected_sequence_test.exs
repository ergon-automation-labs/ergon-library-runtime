defmodule BotArmyLibraryRuntime.LeaderElectionRejectedSequenceTest do
  @moduledoc """
  Measured on air 2026-12-10T14:42-14:57Z: every gtd lease renewal was rejected with
  `wrong last sequence: 2409950` and the node never adopted it, so it held a revision it
  could never write and its consumer served no subjects for 14 minutes.
  """

  use ExUnit.Case, async: true

  alias BotArmyLibraryRuntime.LeaderElection

  test "reads the revision out of the rejection JetStream actually sends" do
    assert LeaderElection.rejected_sequence(
             {:cas_rejected, %{"code" => 400, "description" => "wrong last sequence: 2409950"}}
           ) == 2_409_950
  end

  test "accepts the description without the map wrapper" do
    assert LeaderElection.rejected_sequence({:cas_rejected, "wrong last sequence: 17"}) == 17
  end

  test "a rejection about something else names no revision" do
    assert is_nil(
             LeaderElection.rejected_sequence(
               {:cas_rejected, %{"description" => "message size exceeds maximum"}}
             )
           )
  end

  test "a plain network error is not a revision" do
    assert is_nil(LeaderElection.rejected_sequence(:timeout))
    assert is_nil(LeaderElection.rejected_sequence({:error, :closed}))
  end
end
