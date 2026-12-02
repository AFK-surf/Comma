defmodule SalixIM.Provider.Feishu.MessageRenderer do
  @moduledoc """
  Render ordinary Markdown as a Feishu post. Feishu owns Markdown layout.
  Task cards render as interactive cards (see `render_surface/2`).

  MDEx handles images and literal HTML without changing code nodes. Only
  structured mentions can notify. A mention goes where the text places it
  with `<at user_id="ID">name</at>`, else at the start. An at-tag for an ID
  not in `mentions` rejects the send, so it never shows as text. External images become links, without IO.
  `format: "text"` retains the explicit plain-text transport.
  """

  @behaviour SalixIM.MessageRenderer

  alias SalixIM.Provider.LarkSuite.MessageRenderer, as: SharedRenderer

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @impl true
  def render(input, opts), do: SharedRenderer.render(input, opts, @region)

  @impl true
  defdelegate render_surface(surface, opts), to: SharedRenderer

  @spec validate_request(map()) :: :ok | {:error, String.t()}
  def validate_request(body), do: SharedRenderer.validate_request(body, @region)

  @doc """
  The user IDs a send's `mentions` and `mention_all` name, checked as a post
  checks them (`all` only through `mention_all`). A question card writes them
  as its at-tags.
  """
  @spec mention_ids(term(), term()) :: {:ok, [String.t()]} | {:error, String.t()}
  def mention_ids(mentions, mention_all),
    do: SharedRenderer.mention_ids(mentions, mention_all, @region)
end
