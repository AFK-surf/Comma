defmodule CommaWeb.AdminModelCommand do
  @moduledoc false

  def run(conn, attrs, target_type, target_id, prepare, execute, execution \\ :transactional) do
    case {conn.assigns[:admin_actor], conn.assigns[:comma_user]} do
      {:comma_user, actor} when is_map(actor) ->
        Comma.Admin.run_human_receipted_external_command(
          actor,
          "update_model_selection_policy",
          attrs,
          target_type,
          target_id,
          fn attrs, _actor, _contract -> prepare.(attrs) end,
          execute,
          fn command_id, _command ->
            with {:ok, result} <- Comma.Admin.receipt_result(command_id),
                 do: {:already_applied, result}
          end,
          execution
        )

      _ ->
        {:error, :forbidden}
    end
  end
end
