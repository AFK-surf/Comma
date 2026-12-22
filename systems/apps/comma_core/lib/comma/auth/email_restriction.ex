defmodule Comma.Auth.EmailRestriction do
  @moduledoc """
  Email addresses that can give one person any number of accounts: a domain
  in the excluded domain list (`priv/signup-credit-excluded-domains.json`, or
  `comma.billing.signup_credit_excluded_domains`), a domain previously persisted
  in `comma_restricted_email_domains`, or a domain that receives its mail
  through Cloudflare Email Routing (an MX host under `mx.cloudflare.net`, where
  a catch-all address is free) or a known shared disposable-email MX provider
  (such as `mx.smtp.is` for rotating burner domains or `mail.com`).

  When a domain matches a restricted MX host, the domain is persisted into
  `comma_restricted_email_domains` so it remains restricted even if its MX
  records later change or the domain is reused.

  A restricted address receives no registration or monthly free credits
  (`Comma.Billing.SignupCredits`, `Comma.Billing.FreeMonthlyCredits`), its
  Workspace starts no managed sandbox (`CommaWeb.Coding.SandboxAdmission`),
  and it signs in to no other service through the Comma OAuth/OIDC identity
  provider (`CommaWeb.OauthIdpConsent`, `Comma.OauthIdp.ResourceOwners`).
  It still signs in to Comma itself.

  The MX records are read from DNS when a domain is not already listed. A domain
  without MX records, or one whose lookup fails or times out, is not counted as
  routed, so a resolver outage does not restrict other users.
  """

  import Ecto.Query

  alias Comma.Repo

  @excluded_domains_path Path.expand("../../../priv/signup-credit-excluded-domains.json", __DIR__)
  @external_resource @excluded_domains_path
  @excluded_domains @excluded_domains_path |> File.read!() |> Jason.decode!()

  @cloudflare_mx_suffix ".mx.cloudflare.net"

  # Dedicated catch-all routing or rotating disposable-email MX providers.
  # Never add general-purpose mail providers (e.g., Google, Proton, Fastmail, Mailgun).
  @restricted_mx_bases [
    "mx.cloudflare.net",
    "smtp.is",
    "mail.tm",
    "mail.gw",
    "mail.com",
    "maildrop.cc",
    "guerrillamail.com",
    "mailinator.com",
    "yopmail.com",
    "1secmail.com",
    "dropmail.me",
    "getnada.com",
    "moakt.com",
    "trashmail.com",
    "mailcatch.com",
    "dispostable.com",
    "mailnesia.com"
  ]

  @lookup_opts [timeout: 2_000, retry: 1]

  @doc "Whether `email` is restricted: listed, persisted, or routed through a restricted MX."
  @spec restricted?(term()) :: boolean()
  def restricted?(email), do: listed?(email) or restricted_mx?(email)

  @doc "Whether the domain of `email` is in the static or persisted excluded domain list. No DNS."
  @spec listed?(term()) :: boolean()
  def listed?(email) do
    case domain(email) do
      nil -> false
      domain -> listed_domain?(domain)
    end
  end

  @doc "Whether the domain of `email` receives mail through a restricted MX host."
  @spec restricted_mx?(term()) :: boolean()
  def restricted_mx?(email) do
    case domain(email) do
      nil -> false
      domain -> restricted_mx_domain?(domain)
    end
  end

  @doc "Whether the domain of `email` receives mail through Cloudflare Email Routing."
  @spec cloudflare_routed?(term()) :: boolean()
  def cloudflare_routed?(email) do
    case domain(email) do
      nil -> false
      domain -> mx_matches?(domain, &cloudflare_host?/1)
    end
  end

  @doc "Whether `domain` (lower case) is restricted. One MX lookup when not listed."
  @spec restricted_domain?(String.t()) :: boolean()
  def restricted_domain?(domain), do: listed_domain?(domain) or restricted_mx_domain?(domain)

  defp listed_domain?(domain) do
    static_listed_domain?(domain) or persisted_domain?(domain)
  end

  defp static_listed_domain?(domain) do
    :comma_core
    |> SystemsRuntime.get_env(:signup_credit_excluded_domains, @excluded_domains)
    |> Enum.any?(fn
      "." <> base -> domain == base or String.ends_with?(domain, "." <> base)
      exact -> domain == exact
    end)
  end

  defp persisted_domain?(domain) do
    if repo_available?() do
      Repo.exists?(from(d in "comma_restricted_email_domains", where: d.domain == ^domain))
    else
      false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp persist_domain(domain, reason) do
    if repo_available?() do
      Repo.insert_all(
        "comma_restricted_email_domains",
        [
          %{
            domain: domain,
            reason: reason,
            restricted_at: SystemsClock.timestamp(:utc_datetime_usec)
          }
        ],
        on_conflict: :nothing
      )
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp repo_available?, do: Process.whereis(Repo) != nil

  defp restricted_mx_domain?(domain) do
    case matched_restricted_mx_base(domain) do
      nil ->
        false

      base ->
        persist_domain(domain, "mx:" <> base)
        true
    end
  end

  defp matched_restricted_mx_base(domain) do
    domain
    |> String.to_charlist()
    |> resolver().lookup(:in, :mx, @lookup_opts)
    |> Enum.find_value(fn
      {_preference, host} ->
        host
        |> to_string()
        |> String.downcase()
        |> String.trim_trailing(".")
        |> matching_mx_base()

      _ ->
        nil
    end)
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp mx_matches?(domain, matcher) do
    domain
    |> String.to_charlist()
    |> resolver().lookup(:in, :mx, @lookup_opts)
    |> Enum.any?(fn
      {_preference, host} ->
        host |> to_string() |> String.downcase() |> String.trim_trailing(".") |> matcher.()

      _ ->
        false
    end)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp cloudflare_host?(host), do: String.ends_with?(host, @cloudflare_mx_suffix)

  defp matching_mx_base(host) do
    Enum.find(@restricted_mx_bases, fn base ->
      host == base or String.ends_with?(host, "." <> base)
    end)
  end

  @doc false
  def domain(email) when is_binary(email) do
    case String.split(email, "@", parts: 2) do
      [_local, domain] when domain != "" -> String.downcase(domain)
      _ -> nil
    end
  end

  def domain(_email), do: nil

  # `:inet_res`, or a test's stand-in (SystemsRuntime.Test.NoDNS).
  defp resolver, do: SystemsRuntime.get_env(:comma_core, :mx_resolver, :inet_res)
end
