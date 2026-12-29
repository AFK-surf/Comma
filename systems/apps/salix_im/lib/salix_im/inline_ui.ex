defmodule SalixIM.InlineUI do
  @moduledoc """
  Extracts inline `<UI>...</UI>` restricted JSX blocks from Agent chat messages,
  compiles them to `CIR v1` via `SalixStore.IntelligentUI.Compiler`, persists the
  compiled JSON to VFS CAS (`/.salix/ui/<id>.json`), and converts the block into
  a `dynamic_ui` content part (with plain-text `summary` for <= Level 5 fallback).

  Uses a deterministic VFS path derived from request identity (`request_id` /
  `tool_call_id`) + compiled content hash so retried sends remain idempotent
  without creating orphan files or triggering `idempotency_conflict`.
  """

  alias SalixIM.Ports.AgentWorkspace
  alias SalixStore.IntelligentUI
  alias SalixStore.IntelligentUI.Compiler
  alias SalixStore.IntelligentUI.Scanner

  @max_payload_bytes 256 * 1024
  @max_title_chars 200
  @max_summary_chars 4000

  @spec normalize_agent_content(String.t(), term(), keyword()) ::
          {:ok, list()} | {:error, String.t()}
  def normalize_agent_content(agent_id, content, opts \\ [])

  def normalize_agent_content(agent_id, content, opts)
      when is_binary(agent_id) and is_list(content) and is_list(opts) do
    cond do
      not IntelligentUI.enabled?(opts) ->
        {:ok, content}

      Enum.any?(content, &match?(%{"type" => "dynamic_ui"}, &1)) ->
        if Enum.any?(content, fn
             %{"type" => "text", "text" => text} when is_binary(text) ->
               Scanner.has_ui_tag?(text)

             _ ->
               false
           end) do
          {:error,
           "Invalid inline <UI>: message already contains a dynamic_ui block; emit at most one UI per message"}
        else
          {:ok, content}
        end

      true ->
        transform_blocks(agent_id, content, opts, false, [])
    end
  end

  def normalize_agent_content(_agent_id, content, _opts), do: {:ok, content}

  defp transform_blocks(_agent_id, [], _opts, _converted?, acc), do: {:ok, Enum.reverse(acc)}

  defp transform_blocks(
         agent_id,
         [%{"type" => "text", "text" => text} = block | rest],
         opts,
         false,
         acc
       )
       when is_binary(text) do
    case Scanner.extract_single(text) do
      :none ->
        transform_blocks(agent_id, rest, opts, false, [block | acc])

      {:error, :unclosed_ui} ->
        {:error, "Invalid inline <UI>: unclosed <UI> block; close with </UI>"}

      {:error, :multiple_ui} ->
        {:error, "Invalid inline <UI>: at most one <UI>...</UI> block is allowed per message"}

      {:ok, before_text, ui_src, after_text} ->
        with {:ok, cir} <- compile_inline_ui(ui_src),
             :ok <- validate_metadata(cir),
             {:ok, body} <- encode_and_check_budget(cir),
             {:ok, dynamic_ui_block} <- persist_cir_to_vfs(agent_id, cir, body, opts) do
          emitted =
            [
              maybe_text_block(before_text),
              dynamic_ui_block,
              maybe_text_block(after_text)
            ]
            |> Enum.reject(&is_nil/1)

          transform_blocks(agent_id, rest, opts, true, Enum.reverse(emitted) ++ acc)
        end
    end
  end

  defp transform_blocks(
         agent_id,
         [%{"type" => "text", "text" => text} | rest],
         opts,
         true,
         acc
       )
       when is_binary(text) do
    if Scanner.has_ui_tag?(text) do
      {:error, "Invalid inline <UI>: at most one <UI>...</UI> block is allowed per message"}
    else
      transform_blocks(agent_id, rest, opts, true, [
        %{"type" => "text", "text" => text} | acc
      ])
    end
  end

  defp transform_blocks(agent_id, [block | rest], opts, converted?, acc) do
    transform_blocks(agent_id, rest, opts, converted?, [block | acc])
  end

  @doc """
  Extracts the first complete `<UI ...>...</UI>` block outside Markdown fenced
  code blocks (` ``` ` / `~~~`) and inline code spans (`` `...` ``).
  """
  @spec extract_inline_ui(String.t()) :: :none | {:ok, String.t(), String.t(), String.t()}
  def extract_inline_ui(text) when is_binary(text) do
    Scanner.extract_first(text)
  end

  defp compile_inline_ui(ui_src) do
    case Compiler.compile(ui_src) do
      {:ok, cir} ->
        {:ok, cir}

      {:error, field, reason, _hint} ->
        {:error, "Invalid inline <UI> (#{field}): #{reason}"}
    end
  end

  defp validate_metadata(cir) do
    summary = cir["summary"]
    title = cir["title"]

    cond do
      not is_binary(summary) or String.trim(summary) == "" or
          String.length(summary) > @max_summary_chars ->
        {:error, "Invalid inline <UI> (summary): must be 1..#{@max_summary_chars} characters"}

      not is_nil(title) and
          (not is_binary(title) or String.trim(title) == "" or
             String.length(title) > @max_title_chars) ->
        {:error, "Invalid inline <UI> (title): must be 1..#{@max_title_chars} characters"}

      true ->
        :ok
    end
  end

  defp encode_and_check_budget(cir) do
    case Jason.encode(cir) do
      {:ok, body} when byte_size(body) <= @max_payload_bytes ->
        {:ok, body}

      {:ok, _} ->
        {:error, "Invalid inline <UI> (payload): compiled CIR v1 exceeds 256 KiB"}

      {:error, _} ->
        {:error, "Invalid inline <UI> (payload): compiled CIR v1 is not JSON-encodable"}
    end
  end

  defp persist_cir_to_vfs(agent_id, cir, body, opts) do
    id = deterministic_ui_id(agent_id, body, opts)
    path = "/.salix/ui/" <> id <> ".json"

    with {:ok, _written} <- AgentWorkspace.write(agent_id, path, body),
         {:ok, %{"uuid" => ui_ref}} <- AgentWorkspace.file_ref(agent_id, path) do
      summary = cir["summary"]

      block =
        %{
          "type" => "dynamic_ui",
          "version" => cir["version"],
          "ui_ref" => ui_ref,
          "path" => path,
          "file_name" => id <> ".json",
          "mime_type" => "application/json",
          "summary" => summary,
          "text" => summary
        }
        |> then(fn map ->
          case cir["title"] do
            t when is_binary(t) and t != "" -> Map.put(map, "title", t)
            _ -> map
          end
        end)

      {:ok, block}
    else
      {:error, reason} when is_binary(reason) ->
        {:error, "Failed to persist inline <UI> to VFS: #{reason}"}

      {:error, reason} ->
        {:error, "Failed to persist inline <UI> to VFS: #{inspect(reason)}"}

      _ ->
        {:error, "Failed to persist inline <UI> to VFS"}
    end
  end

  defp deterministic_ui_id(agent_id, body, opts) do
    request_key =
      Keyword.get(opts, :idempotency_key) ||
        Keyword.get(opts, :client_request_id) ||
        Keyword.get(opts, :tool_call_id)

    seed =
      if is_binary(request_key) and request_key != "" do
        "inline-ui:v1:" <> agent_id <> ":" <> request_key <> ":" <> body
      else
        "inline-ui:v1:" <> agent_id <> ":" <> body
      end

    :crypto.hash(:sha256, seed)
    |> binary_part(0, 18)
    |> Base.url_encode64(padding: false)
  end

  defp maybe_text_block(str) do
    trimmed = String.trim(str)
    if trimmed == "", do: nil, else: %{"type" => "text", "text" => trimmed}
  end
end
