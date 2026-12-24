defmodule Comma.ProactiveText do
  @moduledoc """
  Shared text, watched-term, and HTTPS URL utilities for proactive screening,
  portrait matching, research, and evidence collection.
  """

  @https_url_re ~r/https:\/\/(?:[^\s<>\]\)\("）】，。；、！？：》|]+|\([^\s<>\]\)\("）】，。；、！？：》|]*\))+/u
  @trailing_url_punct ~r/[.,;:!?\]\}'"]+$/
  @latin_term_re ~r/^[A-Za-z0-9._ -]+$/

  @doc "Returns trimmed binary or `nil` when empty or non-binary."
  @spec blank_to_nil(term()) :: String.t() | nil
  def blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def blank_to_nil(_other), do: nil

  @doc "Slices `text` to at most `max_bytes` UTF-8 bytes without splitting grapheme clusters."
  @spec slice_utf8(term(), integer()) :: String.t()
  def slice_utf8(text, max_bytes)
      when is_binary(text) and is_integer(max_bytes) and max_bytes > 0 and
             byte_size(text) <= max_bytes,
      do: text

  def slice_utf8(text, max_bytes)
      when is_binary(text) and is_integer(max_bytes) and max_bytes > 0 do
    text
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn g, {acc, used} ->
      size = byte_size(g)

      if used + size > max_bytes,
        do: {:halt, {acc, used}},
        else: {:cont, {[g | acc], used + size}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  def slice_utf8(_text, _max_bytes), do: ""

  @doc "Clips `text` to at most `max_bytes` UTF-8 bytes on a valid character boundary."
  @spec clip_utf8_bytes(term(), pos_integer()) :: String.t()
  def clip_utf8_bytes(text, max_bytes \\ 160)

  def clip_utf8_bytes(text, max_bytes)
      when is_binary(text) and is_integer(max_bytes) and max_bytes > 0 do
    if String.valid?(text) do
      slice_utf8(text, max_bytes)
    else
      case :unicode.characters_to_binary(text, :utf8, :utf8) do
        bin when is_binary(bin) -> slice_utf8(bin, max_bytes)
        {:incomplete, valid, _} -> slice_utf8(valid, max_bytes)
        {:error, valid, _} -> slice_utf8(valid, max_bytes)
      end
    end
  end

  def clip_utf8_bytes(_text, _max_bytes), do: ""

  @doc """
  Returns whether `term` appears in `text`. ASCII/Latin single- or multi-word
  terms require letter/digit/underscore word boundaries; CJK and mixed-script
  terms match case-insensitively as substrings.
  """
  @spec term_in_text?(term(), term(), String.t() | nil) :: boolean()
  def term_in_text?(term, text, downcased_text \\ nil)

  def term_in_text?(term, text, downcased_text) when is_binary(term) and is_binary(text) do
    trimmed = String.trim(term)

    cond do
      trimmed == "" or text == "" ->
        false

      Regex.match?(@latin_term_re, trimmed) ->
        Regex.match?(
          ~r/(?:^|[^A-Za-z0-9_])#{Regex.escape(trimmed)}(?:$|[^A-Za-z0-9_])/iu,
          text
        )

      true ->
        down = downcased_text || String.downcase(text)
        String.contains?(down, String.downcase(trimmed))
    end
  end

  def term_in_text?(_term, _text, _downcased_text), do: false

  @doc "Scans all `https://` URLs in `text` and strips trailing prose punctuation."
  @spec scan_https_urls(term()) :: [String.t()]
  def scan_https_urls(text) when is_binary(text) do
    @https_url_re
    |> Regex.scan(text)
    |> List.flatten()
    |> Enum.map(&strip_trailing_url_punct/1)
  end

  def scan_https_urls(_other), do: []

  @doc "Strips trailing prose punctuation (including unmatched closing parens) from a scanned URL."
  @spec strip_trailing_url_punct(String.t()) :: String.t()
  def strip_trailing_url_punct(url) when is_binary(url) do
    stripped = Regex.replace(@trailing_url_punct, url, "")

    if String.ends_with?(stripped, ")") and unbalanced_closing_parens?(stripped) do
      stripped |> String.slice(0, String.length(stripped) - 1) |> strip_trailing_url_punct()
    else
      stripped
    end
  end

  defp unbalanced_closing_parens?(text) do
    opens = text |> String.graphemes() |> Enum.count(&(&1 == "("))
    closes = text |> String.graphemes() |> Enum.count(&(&1 == ")"))
    closes > opens
  end
end
