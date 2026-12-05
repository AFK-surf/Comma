defmodule SalixIM.QQTaskCardTeamQuotaTest do
  use ExUnit.Case, async: true

  alias SalixIM.QQTaskCard

  test "QQTaskCard recognizes team_member_cap and team_pool_exhausted exhaustion scopes" do
    for scope <- ["team_member_cap", "team_pool_exhausted"] do
      rec = %{
        "conversation_id" => "cnv_1",
        "conversation_title" => "Quarterly Review",
        "conversation_status" => "active",
        "participant_payload" => %{
          "projection" => "qq_task_card",
          "chat_id" => "group:g1",
          "last_notice" => "blocked:" <> scope,
          "last_lifecycle" => "active"
        },
        "message_metadata" => %{
          "qq_task_activity" => %{
            "state" => "error",
            "issue" => "insufficient_credits",
            "issue_detail" => %{"exhaustion_scope" => scope}
          }
        }
      }

      # Returning :task_card_current proves notice/3 resolved to "blocked:" <> scope
      # rather than generic "blocked:insufficient_credits" or "blocked:runtime_error".
      assert {:ok, :task_card_current} = QQTaskCard.deliver(%{}, rec)
    end
  end

  test "QQTaskCard recognizes subscription_authentication_required" do
    rec = %{
      "conversation_id" => "cnv_sub",
      "conversation_title" => "Model Check",
      "conversation_status" => "active",
      "participant_payload" => %{
        "projection" => "qq_task_card",
        "chat_id" => "group:g1",
        "last_notice" => "blocked:subscription_authentication_required",
        "last_lifecycle" => "active"
      },
      "message_metadata" => %{
        "qq_task_activity" => %{
          "state" => "error",
          "issue" => "subscription_authentication_required"
        }
      }
    }

    assert {:ok, :task_card_current} = QQTaskCard.deliver(%{}, rec)
  end
end
