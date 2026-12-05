defmodule SalixAgent.Tools.Recommendations do
  @moduledoc false

  @normal_auto_wait_seconds SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()

  def defs do
    [
      {"recommendation.read",
       "Read the current owner Routine snapshot and freshness state without fetching sources or starting a run. Missing or stale evidence is not proof of no work. Reuse selected items; do not repeat source relevance filtering.",
       read_schema(), &__MODULE__.read/2, @normal_auto_wait_seconds,
       [safety: "read", roles: ["router"], runtimes: [:internal]]},
      {"recommendation.dismiss",
       "Remove one matter from the user's Routine when the user says they do not want to hear about it. Pass the source_id and url of one attention_items entry from recommendation.read. Later briefings and automatic messages leave it out; Routine keeps the user's 200 most recent dismissals. The user's open apps show the change at their next briefing read.",
       dismiss_schema(), &__MODULE__.dismiss/2, @normal_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]},
      {"recommendation.add",
       "Add one matter to the user's Routine when they ask for it, such as an item of a to-do checklist (\"加到例程\"). Pass its title as the user's own task, an optional detail (when, from whom) and an optional url of its source; with a url, its Routine row links there and offers \"Don't remind me\". Routine shows added matters as the first card of every briefing until removed and keeps at most 4: on routine_added_items_full, ask which to remove. recommendation.read lists them as added_items.",
       add_schema(), &__MODULE__.add/2, @normal_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]},
      {"recommendation.remove_added",
       "Remove one matter the user added to Routine, by the id recommendation.read lists in added_items, when they say it is done or no longer wanted.",
       remove_added_schema(), &__MODULE__.remove_added/2, @normal_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  def read(args, ctx) do
    case adapter().read(args, ctx) do
      {:ok, result} -> Jason.encode!(result)
      {:error, reason} -> raise "recommendation read rejected: #{inspect(reason)}"
    end
  end

  def dismiss(args, ctx) do
    case adapter().dismiss(args, ctx) do
      {:ok, result} -> Jason.encode!(result)
      {:error, reason} -> raise "recommendation dismissal rejected: #{inspect(reason)}"
    end
  end

  def add(args, ctx) do
    case adapter().add(args, ctx) do
      {:ok, result} -> Jason.encode!(result)
      {:error, reason} -> raise "recommendation add rejected: #{inspect(reason)}"
    end
  end

  def remove_added(args, ctx) do
    case adapter().remove_added(args, ctx) do
      {:ok, result} -> Jason.encode!(result)
      {:error, reason} -> raise "recommendation removal rejected: #{inspect(reason)}"
    end
  end

  defp adapter,
    do: SystemsRuntime.get_env(:salix_agent, :recommendation_adapter_mod)

  defp read_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => [],
      "properties" => %{
        "source_id" => bounded_string(128),
        "source_url" => bounded_string(65_536),
        "scope" => %{"type" => "string", "enum" => ["status"]}
      },
      "description" =>
        "Use {} for the bounded published overview, {scope: status} for a current failure, or source_id and source_url from an attention_items read recipe for that exact selected matter. This reads published Routine evidence, not live provider state."
    }
  end

  defp dismiss_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["source_id", "source_url"],
      "properties" => %{
        "source_id" => bounded_string(128),
        "source_url" => bounded_string(65_536)
      }
    }
  end

  defp add_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["title"],
      "properties" => %{
        "title" => bounded_string(120),
        "detail" => bounded_string(400),
        "url" => bounded_string(65_536)
      }
    }
  end

  defp remove_added_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["id"],
      "properties" => %{"id" => bounded_string(64)}
    }
  end

  defp bounded_string(max_length),
    do: %{"type" => "string", "minLength" => 1, "maxLength" => max_length}
end
