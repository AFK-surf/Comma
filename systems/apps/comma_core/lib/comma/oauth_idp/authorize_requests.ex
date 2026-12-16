defmodule Comma.OauthIdp.AuthorizeRequests do
  @moduledoc """
  One-time server-side custody for in-flight authorization requests
  (docs/identity-security.md): the authorize GET validates the
  request and stores its parameters under an opaque handle; the consent
  POST trusts **only** the handle — resubmitted query parameters are
  never a source of truth, which closes the parameter-confusion surface
  between what the user saw and what gets approved.

  Rows are single-use: `consume/2` is an atomic compare-and-set on
  `consumed_at`, so a replayed consent POST (double-click, resubmitted
  form, stolen handle) loses the race and fails closed. Expiry is
  enforced in the same UPDATE. Expired rows are swept opportunistically
  on insert; there is no background job to operate.
  """

  import Ecto.Query

  alias Comma.Repo

  @ttl_seconds 600
  @sweep_grace_seconds 3_600
  # AGENTS.md bounds request-path work: one authorize GET deletes at
  # most this many expired rows. A backlog drains across subsequent
  # requests instead of making one user's login own it.
  @sweep_batch_limit 100

  defmodule Request do
    @moduledoc false
    use Ecto.Schema

    @primary_key {:id, :binary_id, autogenerate: false}
    schema "comma_oauth_authorize_requests" do
      field(:csrf_token, :string)
      field(:user_id, :string)
      field(:client_id, :binary_id)
      field(:redirect_uri, :string)
      field(:scope, :string)
      field(:state, :string)
      field(:nonce, :string)
      field(:code_challenge, :string)
      field(:code_challenge_method, :string)
      # Normalized interactive prompt values (`login`, `select_account`,
      # `consent`) and the login session that satisfied them; see
      # `consume_for_resume/2`.
      field(:prompt, :string)
      field(:authenticated_session_id, :string)
      field(:authenticated_kind, :string)
      # The issuer origin the request arrived at; every later step must
      # arrive at the same one. `NULL` (older rows) is the primary issuer.
      field(:issuer, :string)
      field(:expires_at, :utc_datetime_usec)
      field(:consumed_at, :utc_datetime_usec)

      timestamps(
        type: :utc_datetime_usec,
        autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
      )
    end
  end

  @doc """
  Stores a validated authorization request and returns the row. The
  handle (`id`) and `csrf_token` are both random; the CSRF token is
  bound to this one request, so it needs no session coupling and dies
  with the handle.
  """
  @spec create!(%{
          required(:user_id) => String.t() | nil,
          required(:client_id) => String.t(),
          required(:redirect_uri) => String.t(),
          required(:scope) => String.t(),
          optional(:state) => String.t() | nil,
          optional(:nonce) => String.t() | nil,
          optional(:prompt) => String.t() | nil,
          required(:issuer) => String.t(),
          required(:code_challenge) => String.t(),
          required(:code_challenge_method) => String.t()
        }) :: Request.t()
  def create!(attrs) do
    sweep_expired()

    now = SystemsClock.utc_now()

    Repo.insert!(%Request{
      id: SystemsRuntime.Proc.uuid(),
      csrf_token: Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false),
      user_id: attrs[:user_id],
      client_id: attrs.client_id,
      redirect_uri: attrs.redirect_uri,
      scope: attrs.scope,
      state: attrs[:state],
      nonce: attrs[:nonce],
      prompt: normalize_prompt(attrs[:prompt]),
      issuer: attrs.issuer,
      code_challenge: attrs.code_challenge,
      code_challenge_method: attrs.code_challenge_method,
      expires_at: DateTime.add(now, @ttl_seconds, :second)
    })
  end

  @doc """
  Atomically consumes the handle for the given user at `issuer`. Exactly
  one caller can ever succeed; expired, already-consumed, unknown,
  other-user, and other-issuer handles all return `:error`
  indistinguishably.
  """
  @spec consume(String.t(), String.t(), String.t()) :: {:ok, Request.t()} | :error
  def consume(handle, user_id, issuer)
      when is_binary(handle) and is_binary(user_id) and is_binary(issuer) do
    with {:ok, _uuid} <- Ecto.UUID.cast(handle) do
      now = SystemsClock.utc_now()

      query =
        from(r in Request,
          where:
            r.id == ^handle and is_nil(r.consumed_at) and r.expires_at > ^now and
              r.user_id == ^user_id,
          select: r
        )
        |> at_issuer(issuer)

      case Repo.update_all(query, set: [consumed_at: now, updated_at: now]) do
        {1, [request]} -> {:ok, request}
        {0, _none} -> :error
      end
    else
      :error -> :error
    end
  end

  @doc """
  Atomically consumes a logged-out (anonymous) handle: a row stored by
  the authorize endpoint before redirecting the user to the login page
  (RFC §5). Only rows with no bound user qualify — a consent-stage
  handle (bound to a user) can never be replayed through the resume
  path. Same one-shot semantics as `consume/2`: exactly one caller
  succeeds; expired, consumed, unknown, and user-bound handles are
  indistinguishable errors.
  """
  @spec consume_anonymous(String.t()) :: {:ok, Request.t()} | :error
  def consume_anonymous(handle) when is_binary(handle) do
    with {:ok, _uuid} <- Ecto.UUID.cast(handle) do
      now = SystemsClock.utc_now()

      query =
        from(r in Request,
          where:
            r.id == ^handle and is_nil(r.consumed_at) and r.expires_at > ^now and
              is_nil(r.user_id),
          select: r
        )

      case Repo.update_all(query, set: [consumed_at: now, updated_at: now]) do
        {1, [request]} -> {:ok, request}
        {0, _none} -> :error
      end
    else
      :error -> :error
    end
  end

  @interactive_prompts ["login", "select_account", "consent"]

  @doc """
  The interactive OIDC `prompt` values a stashed request keeps, in a fixed
  order and space-separated (`nil` when none). `none` is never stashed: a
  silent request is answered at once.
  """
  @spec normalize_prompt(term()) :: String.t() | nil
  def normalize_prompt(prompt) when is_binary(prompt) do
    values = String.split(prompt)

    case Enum.filter(@interactive_prompts, &(&1 in values)) do
      [] -> nil
      kept -> Enum.join(kept, " ")
    end
  end

  def normalize_prompt(_prompt), do: nil

  @doc "The prompt values of a stored or raw `prompt` string."
  @spec prompt_values(String.t() | nil) :: [String.t()]
  def prompt_values(prompt) when is_binary(prompt), do: String.split(prompt)
  def prompt_values(_prompt), do: []

  @doc """
  Records that the login session `session_id` satisfied a pending logged-out
  handle: `kind` is `"login"` (a fresh login on the hosted page) or
  `"select_account"` (the user chose to continue with the signed-in account).
  Only an unconsumed, unexpired anonymous row of `issuer` qualifies.
  """
  @spec mark_authenticated(String.t(), String.t(), String.t(), String.t()) :: :ok | :error
  def mark_authenticated(handle, session_id, kind, issuer)
      when is_binary(handle) and is_binary(session_id) and kind in ["login", "select_account"] and
             is_binary(issuer) do
    with {:ok, _uuid} <- Ecto.UUID.cast(handle) do
      now = SystemsClock.utc_now()

      query =
        from(r in Request,
          where:
            r.id == ^handle and is_nil(r.consumed_at) and r.expires_at > ^now and
              is_nil(r.user_id)
        )
        |> at_issuer(issuer)

      case Repo.update_all(query,
             set: [
               authenticated_session_id: session_id,
               authenticated_kind: kind,
               updated_at: now
             ]
           ) do
        {1, _rows} -> :ok
        {0, _rows} -> :error
      end
    end
  end

  def mark_authenticated(_handle, _session_id, _kind, _issuer), do: :error

  @doc """
  Atomically consumes a logged-out handle on the resume GET for the login
  session `session_id`, in one `UPDATE ... RETURNING`:

    * a `login` prompt needs a fresh hosted login by exactly this session;
    * a `select_account` prompt needs that, or an explicit account choice
      for exactly this session;
    * a handle the hosted page recorded a session on resumes only for that
      session, whatever the prompt (two tabs sharing one cookie jar cannot
      swap accounts);
    * any other handle accepts any valid session (the frontend login page
      cannot record a proof).

  The handle resumes only at the issuer it was stashed at. Expired,
  consumed, unknown, user-bound, other-issuer and unproven handles are the
  same `:error`.
  """
  @spec consume_for_resume(String.t(), String.t(), String.t()) :: {:ok, Request.t()} | :error
  def consume_for_resume(handle, session_id, issuer)
      when is_binary(handle) and is_binary(session_id) and is_binary(issuer) do
    with {:ok, _uuid} <- Ecto.UUID.cast(handle) do
      now = SystemsClock.utc_now()

      query =
        from(r in Request,
          where:
            r.id == ^handle and is_nil(r.consumed_at) and r.expires_at > ^now and
              is_nil(r.user_id) and
              (is_nil(r.authenticated_session_id) or r.authenticated_session_id == ^session_id) and
              (not fragment("coalesce(?, '') ~ '(^| )login( |$)'", r.prompt) or
                 (r.authenticated_kind == "login" and r.authenticated_session_id == ^session_id)) and
              (not fragment("coalesce(?, '') ~ '(^| )select_account( |$)'", r.prompt) or
                 (r.authenticated_kind in ["login", "select_account"] and
                    r.authenticated_session_id == ^session_id)),
          select: r
        )
        |> at_issuer(issuer)

      case Repo.update_all(query, set: [consumed_at: now, updated_at: now]) do
        {1, [request]} -> {:ok, request}
        {0, _none} -> :error
      end
    end
  end

  def consume_for_resume(_handle, _session_id, _issuer), do: :error

  @doc """
  Reads a pending logged-out handle without consuming it: the hosted login
  page (`CommaWeb.OauthIdpLogin`) renders for it and checks its CSRF token
  on every form post, and the handle is consumed only by the resume GET.
  Expired, consumed, unknown, user-bound, and other-issuer handles all
  return `:error`.
  """
  @spec fetch_anonymous(String.t(), String.t()) :: {:ok, Request.t()} | :error
  def fetch_anonymous(handle, issuer) when is_binary(handle) and is_binary(issuer) do
    with {:ok, _uuid} <- Ecto.UUID.cast(handle) do
      now = SystemsClock.utc_now()

      query =
        from(r in Request,
          where:
            r.id == ^handle and is_nil(r.consumed_at) and r.expires_at > ^now and
              is_nil(r.user_id)
        )
        |> at_issuer(issuer)

      case Repo.one(query) do
        %Request{} = request -> {:ok, request}
        nil -> :error
      end
    end
  end

  def fetch_anonymous(_handle, _issuer), do: :error

  @doc """
  Deletes all pending or historical OAuth authorize requests bound to `user_id`.
  """
  @spec delete_for_user(String.t(), keyword()) :: :ok
  def delete_for_user(user_id, opts \\ []) when is_binary(user_id) do
    repo = Keyword.get(opts, :repo, Repo)
    _ = repo.delete_all(from(r in Request, where: r.user_id == ^user_id))
    :ok
  end

  # A row with no issuer predates issuer binding and belongs to the
  # primary issuer.
  defp at_issuer(query, issuer) do
    primary = Comma.OauthIdp.primary_issuer()
    where(query, [r], fragment("coalesce(?, ?)", r.issuer, ^primary) == ^issuer)
  end

  defp sweep_expired do
    cutoff = DateTime.add(SystemsClock.utc_now(), -@sweep_grace_seconds, :second)

    batch =
      from(r in Request,
        where: r.expires_at < ^cutoff,
        limit: @sweep_batch_limit,
        select: r.id
      )

    Repo.delete_all(from(r in Request, where: r.id in subquery(batch)))
  end
end
