defmodule BridgeForTeams.OrgSlug do
  @moduledoc """
  The one organization slug and name policy.

  A slug is 3 to 40 characters: lowercase ASCII letters, digits, and single
  hyphens, with a letter or digit at each end. Reserved words are the
  top-level paths of `comma.surf` (website, dashboard, and API), so an org URL
  can never shadow a product page.

  A name is 2 to 80 characters after trimming, with no control, format
  (zero-width or bidirectional override), or line-break characters.
  """

  @min_length 3
  @max_length 40
  @format ~r/\A[a-z0-9](?:[a-z0-9]|-(?!-)){1,38}[a-z0-9]\z/

  # Top-level paths of the website (`website/`, `website/public/_redirects`),
  # the CFT dashboard (`BridgeForTeamsWeb.DashboardRouter`), the Comma API
  # (`CommaWeb.Router`), and product words that a team URL must not take.
  @reserved ~w(
    about account accounts admin agent agents api app apps assets auth
    automations billing blog bridge c cli cloud comma compare connect contact
    dashboard data-use dev developer developers docs download downloads e2e
    enterprise es-419 favicon health help home index integrations invite
    invites join legal live locale login logout me mentions messages mobile
    models new oauth oauth2 onboarding org orgs organization organizations
    pricing privacy proactive public ready robots root s salix security
    self-host settings share signup site sitemap skills static stations status
    support system team teams terms user users v1 v2 well-known workspace
    workspaces www zh-tw members
  )

  @name_min 2
  @name_max 80
  # Cc: control characters (line breaks included); Cf: format characters
  # (zero-width and bidirectional overrides); Zl/Zp: line and paragraph separators.
  @name_forbidden ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u

  @doc "Every reserved slug."
  @spec reserved() :: [String.t()]
  def reserved, do: @reserved

  @doc "Trim and lowercase a slug candidate. Non-strings become `\"\"`."
  @spec normalize(term()) :: String.t()
  def normalize(slug) when is_binary(slug), do: slug |> String.trim() |> String.downcase()
  def normalize(_slug), do: ""

  @doc "Check a normalized slug against the format and the reserved list."
  @spec validate(String.t()) :: :ok | {:error, :invalid_format | :reserved}
  def validate(slug) when is_binary(slug) do
    cond do
      not Regex.match?(@format, slug) -> {:error, :invalid_format}
      slug in @reserved -> {:error, :reserved}
      true -> :ok
    end
  end

  def validate(_slug), do: {:error, :invalid_format}

  @doc """
  A valid slug derived from a display name, or `""` when none can be made.
  `max` caps the length so that a caller can append a suffix.
  """
  @spec slugify(term(), pos_integer()) :: String.t()
  def slugify(name, max \\ @max_length)

  def slugify(name, max) when is_binary(name) do
    slug =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, max)
      |> String.trim("-")

    if byte_size(slug) >= @min_length and validate(slug) == :ok, do: slug, else: ""
  end

  def slugify(_name, _max), do: ""

  @doc """
  Slug candidates for a new organization named `name` with id `org_id`, in
  order of preference: the slugified name, the name with a short id suffix,
  `team-<hex org id>`, then three random suffixes. Every candidate is valid,
  so a caller tries each until the unique index accepts one.
  """
  @spec candidates(term(), String.t()) :: [String.t()]
  def candidates(name, org_id) when is_binary(org_id) do
    hex = String.replace(org_id, "-", "")
    short8 = String.slice(hex, 0, 8)
    base = slugify(name)
    short_base = slugify(name, @max_length - 9)

    primary =
      if base != "" do
        [base, "#{short_base}-#{short8}", "team-" <> hex]
      else
        ["team-" <> hex]
      end

    random_suffixes =
      for _ <- 1..3 do
        suffix = Base.encode16(SystemsRuntime.Proc.random_bytes(3), case: :lower)
        if base != "", do: "#{short_base}-#{suffix}", else: "team-#{short8}-#{suffix}"
      end

    Enum.uniq(primary ++ random_suffixes)
  end

  @doc "Check a display name. Callers trim it first."
  @spec validate_name(String.t()) :: :ok | {:error, String.t()}
  def validate_name(name) when is_binary(name) do
    length = String.length(name)

    cond do
      length < @name_min -> {:error, "should be at least #{@name_min} characters"}
      length > @name_max -> {:error, "should be at most #{@name_max} characters"}
      Regex.match?(@name_forbidden, name) -> {:error, "has invalid characters"}
      true -> :ok
    end
  end

  def validate_name(_name), do: {:error, "is invalid"}

  @doc "Trim the name change and normalize the slug change of `changeset`."
  @spec normalize_changes(Ecto.Changeset.t(), atom(), atom()) :: Ecto.Changeset.t()
  def normalize_changes(changeset, name_field, slug_field) do
    changeset
    |> Ecto.Changeset.update_change(name_field, &if(is_binary(&1), do: String.trim(&1), else: &1))
    |> Ecto.Changeset.update_change(slug_field, &if(is_binary(&1), do: normalize(&1), else: &1))
  end

  @doc """
  Validate the name and slug of `changeset`. Each check runs only when its
  field changes, so an existing row keeps a legacy value until it is changed.
  """
  @spec validate_changes(Ecto.Changeset.t(), atom(), atom()) :: Ecto.Changeset.t()
  def validate_changes(changeset, name_field, slug_field) do
    changeset
    |> Ecto.Changeset.validate_change(name_field, fn ^name_field, name ->
      case validate_name(name) do
        :ok -> []
        {:error, message} -> [{name_field, message}]
      end
    end)
    |> Ecto.Changeset.validate_change(slug_field, fn ^slug_field, slug ->
      case validate(slug) do
        :ok -> []
        {:error, :reserved} -> [{slug_field, {"is reserved", [validation: :reserved]}}]
        {:error, :invalid_format} -> [{slug_field, {"has invalid format", [validation: :format]}}]
      end
    end)
  end

  @doc "The maximum slug length."
  @spec max_length() :: pos_integer()
  def max_length, do: @max_length
end
