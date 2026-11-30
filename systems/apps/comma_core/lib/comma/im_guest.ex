defmodule Comma.IMGuest do
  @moduledoc """
  Unbound IM guest preview lifecycle for iMessage (Photon dedicated lines) and
  Telegram private chats.

  Reuses `Comma.GuestMode`'s `kind = "guest"` User, router-only Guest Workspace,
  shared guest Salix Tenant, and `Comma.Workers.GuestImport`. Each IM peer gets
  at most one guest User and one metered `BillingCore` trial grant so
  disconnecting or converting never resets free credits.

  Claim tokens (`cimc_*`) authenticate an IM-to-account conversion link. Only
  their SHA-256 digests and random nonces are stored in Postgres; active links
  are reused across messages until expiry or conversion so normal chatting never
  evicts a link already shown to the user. `preview_claim/1` is read-only so
  link preview crawlers never mutate bindings; conversion requires an
  authenticated registered User and atomic DB locks on both the peer row and
  guest User.
  """

  import Ecto.Query
  require Logger

  alias Comma.Accounts.User
  alias Comma.Data.{ExternalOperation, IMGuestClaim, IMGuestEntryToken, IMGuestPeer}
  alias Comma.{Accounts, GuestMode, Repo, Workspaces}
  alias Ecto.Multi

  @claim_prefix "cimc_"
  @entry_prefix "g_"
  @claim_ttl_seconds 24 * 60 * 60
  @claim_refresh_threshold_seconds 23 * 60 * 60
  @entry_ttl_seconds 15 * 60
  @entry_verified_ttl_seconds 24 * 60 * 60
  @max_active_claims_per_guest 20
  @exhausted_notice_interval_seconds 10 * 60
  @max_guest_message_chars 2_000
  @guest_rpm_limit 5
  @guest_hourly_limit 25
  @convergence_busy_retries 15
  @convergence_busy_sleep_ms 100
  @trial_grant_policy %{
    "usage_credits" => %{"mode" => "metered", "resource_kinds" => ["llm"]}
  }

  def claim_prefix, do: @claim_prefix
  def entry_prefix, do: @entry_prefix
  def max_guest_message_chars, do: @max_guest_message_chars

  @doc "True when IM guest preview is enabled and has a guest Salix Tenant."
  def enabled? do
    case GuestMode.get_policy() do
      {:ok, policy} -> GuestMode.im_available?(policy)
      _ -> false
    end
  end

  @doc "True when IM guest preview is enabled for a specific provider (`imessage` or `telegram`)."
  def enabled?(provider) when provider in ~w(imessage telegram) do
    case GuestMode.get_policy() do
      {:ok, policy} -> GuestMode.im_channel_available?(policy, provider)
      _ -> false
    end
  end

  def enabled?(_provider), do: false

  @doc """
  True when an already-admitted unconverted IM guest may continue chatting.
  When the kill switch (`im_enabled` or the channel toggle) is turned off and
  `im_pause_existing_when_disabled` is true, existing guests are paused too.
  """
  def existing_guest_allowed?(provider) when provider in ~w(imessage telegram) do
    case GuestMode.get_policy() do
      {:ok, policy} ->
        GuestMode.im_channel_available?(policy, provider) or
          policy["im_pause_existing_when_disabled"] != true

      _ ->
        false
    end
  end

  def existing_guest_allowed?(_provider), do: false

  @doc "True when Telegram guest admission requires a signed landing-page `/start g_…` entry token."
  def telegram_entry_token_required? do
    case GuestMode.get_policy() do
      {:ok, policy} -> policy["telegram_require_entry_token"] == true
      _ -> false
    end
  end

  @doc """
  Issues a single-use Telegram entry token (`g_…`, 34 chars <= Telegram's 64-char
  `/start` payload cap) for verified landing-page visitors.
  """
  def issue_telegram_entry_token do
    now = SystemsClock.utc_now()
    expires_at = DateTime.add(now, @entry_ttl_seconds, :second)

    token =
      @entry_prefix <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(24), padding: false)

    %IMGuestEntryToken{}
    |> IMGuestEntryToken.changeset(%{
      token_hash: token_hash(token),
      provider: "telegram",
      expires_at: expires_at,
      inserted_at: now
    })
    |> Repo.insert()
    |> case do
      {:ok, _row} ->
        prune_expired_entry_tokens_best_effort(now, 100)
        {:ok, %{"token" => token, "expires_at" => DateTime.to_unix(expires_at)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Atomically claims a landing-page Telegram entry token for `telegram_user_id`.
  Idempotent if the same Telegram user repeats `/start g_<token>`.
  """
  def claim_telegram_entry_token(token, telegram_user_id)
      when is_binary(token) and is_binary(telegram_user_id) do
    normalized = normalize_peer_id(telegram_user_id)
    now = SystemsClock.utc_now()

    if String.starts_with?(token, @entry_prefix) and normalized != "" do
      Repo.transaction(fn ->
        row =
          Repo.one(
            from(entry in IMGuestEntryToken,
              where: entry.token_hash == ^token_hash(token) and entry.provider == "telegram",
              lock: "FOR UPDATE"
            )
          )

        cond do
          is_nil(row) ->
            Repo.rollback(:im_guest_entry_token_invalid)

          row.claimed_peer_id == normalized ->
            :ok

          not is_nil(row.claimed_peer_id) ->
            Repo.rollback(:im_guest_entry_token_invalid)

          DateTime.compare(row.expires_at, now) != :gt ->
            Repo.rollback(:im_guest_entry_token_invalid)

          true ->
            row
            |> Ecto.Changeset.change(%{claimed_peer_id: normalized, claimed_at: now})
            |> Repo.update!()

            :ok
        end
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :im_guest_entry_token_invalid}
    end
  end

  def claim_telegram_entry_token(_token, _peer_id), do: {:error, :im_guest_entry_token_invalid}

  @doc "True if `telegram_user_id` claimed a valid landing-page entry token recently."
  def telegram_entry_verified?(telegram_user_id) when is_binary(telegram_user_id) do
    normalized = normalize_peer_id(telegram_user_id)
    cutoff = DateTime.add(SystemsClock.utc_now(), -@entry_verified_ttl_seconds, :second)

    Repo.exists?(
      from(entry in IMGuestEntryToken,
        where:
          entry.provider == "telegram" and entry.claimed_peer_id == ^normalized and
            entry.claimed_at >= ^cutoff
      )
    )
  end

  def telegram_entry_verified?(_peer_id), do: false

  @doc """
  Enforces per-peer guest anti-abuse limits before invoking the Router:
  1. Single-message length cap (`#{@max_guest_message_chars}` chars).
  2. Fixed-window per-peer rate limit (`#{@guest_rpm_limit}`/min and `#{@guest_hourly_limit}`/hour).
  Also updates the peer's remembered `locale` (`en` or `zh`) when explicitly
  detected so later system notices (like conversion confirmation) match the
  user's language.
  """
  def check_inbound_guard(provider, peer_id, text, opts \\ [])
      when provider in ~w(imessage telegram) and is_binary(peer_id) do
    if is_binary(text) and String.length(text) > @max_guest_message_chars do
      {:error, :im_guest_message_too_long}
    else
      normalized = normalize_peer_id(peer_id)
      now = SystemsClock.utc_now()
      locale = normalize_locale(Keyword.get(opts, :locale))

      Repo.transaction(fn ->
        case Repo.one(
               from(row in IMGuestPeer,
                 where: row.provider == ^provider and row.peer_id == ^normalized,
                 lock: "FOR UPDATE"
               )
             ) do
          nil ->
            Repo.rollback(:not_found)

          %IMGuestPeer{} = peer ->
            {win_start, win_count} =
              advance_window(peer.inbound_window_started_at, peer.inbound_window_count, now, 60)

            {hr_start, hr_count} =
              advance_window(peer.inbound_hour_started_at, peer.inbound_hour_count, now, 3_600)

            cond do
              win_count > @guest_rpm_limit ->
                Repo.rollback(:im_guest_rate_limited)

              hr_count > @guest_hourly_limit ->
                Repo.rollback(:im_guest_rate_limited)

              true ->
                changes =
                  %{
                    inbound_window_started_at: win_start,
                    inbound_window_count: win_count,
                    inbound_hour_started_at: hr_start,
                    inbound_hour_count: hr_count
                  }
                  |> then(fn c ->
                    if locale in ~w(en zh) and locale != peer.locale,
                      do: Map.put(c, :locale, locale),
                      else: c
                  end)

                peer |> Ecto.Changeset.change(changes) |> Repo.update!()
                :ok
            end
        end
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  True when `workspace_id` belongs to any IM guest peer. All IM guest Workspaces
  are excluded from `free_router_models` so setting trial credits to 0 never
  turns into unlimited free LLM access.
  """
  def metered_guest_workspace?(workspace_id) when is_binary(workspace_id) do
    Repo.exists?(
      from(peer in IMGuestPeer,
        where: peer.guest_workspace_id == ^workspace_id
      )
    )
  end

  def metered_guest_workspace?(_workspace_id), do: false

  def get_peer(provider, peer_id) when provider in ~w(imessage telegram) and is_binary(peer_id) do
    Repo.get_by(IMGuestPeer, provider: provider, peer_id: normalize_peer_id(peer_id))
  end

  def get_peer(_provider, _peer_id), do: nil

  def get_peer_by_guest_user(guest_user_id) when is_binary(guest_user_id) do
    Repo.get_by(IMGuestPeer, guest_user_id: guest_user_id)
  end

  def get_peer_by_guest_user(_guest_user_id), do: nil

  @doc """
  Idempotently admits an unbound IM peer into a router-only Guest Workspace or
  returns its existing active guest peer.

  Peers that already converted to a registered account are never given a fresh
  trial (`{:error, :im_guest_already_converted}`).
  """
  def admit_or_get_peer(provider, peer_id, attrs \\ %{})

  def admit_or_get_peer(provider, peer_id, attrs)
      when provider in ~w(imessage telegram) and is_binary(peer_id) and is_map(attrs) do
    normalized = normalize_peer_id(peer_id)

    if normalized == "" do
      {:error, :invalid_im_guest_peer}
    else
      case get_peer(provider, normalized) do
        %IMGuestPeer{} = existing ->
          record_admit_telemetry(provider, peer_lane(existing), reuse_peer(existing, attrs))

        nil ->
          create_peer(provider, normalized, attrs)
      end
    end
  end

  def admit_or_get_peer(_provider, _peer_id, _attrs), do: {:error, :invalid_im_guest_peer}

  @doc "Remaining active trial LLM credits for a guest Workspace's billing account."
  def remaining_trial_credits(workspace, guest_user_id \\ nil)

  def remaining_trial_credits(%{"billing_account_id" => account_id}, guest_user_id)
      when is_binary(account_id) and account_id != "" do
    now = SystemsClock.utc_now()

    {sql, params} =
      if is_binary(guest_user_id) and guest_user_id != "" do
        {"""
         SELECT COALESCE(SUM(remaining_credits), 0)::bigint
         FROM credit_grants
         WHERE id = $1
           AND billing_account_id = $2
           AND status = 'active'
           AND (expires_at IS NULL OR expires_at > $3)
         """, [trial_grant_id(guest_user_id), account_id, now]}
      else
        {"""
         SELECT COALESCE(SUM(remaining_credits), 0)::bigint
         FROM credit_grants
         WHERE billing_account_id = $1
           AND status = 'active'
           AND (expires_at IS NULL OR expires_at > $2)
         """, [account_id, now]}
      end

    case Ecto.Adapters.SQL.query(BillingCore.Repo, sql, params) do
      {:ok, %{rows: [[credits]]}} when is_integer(credits) -> {:ok, credits}
      {:ok, _} -> {:ok, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  def remaining_trial_credits(_workspace, _guest_user_id), do: {:ok, 0}

  @doc "Checks whether an IM guest peer still has trial budget to invoke the Router."
  def check_budget(%IMGuestPeer{converted_user_id: user_id}, _workspace)
      when is_binary(user_id),
      do: {:error, :im_guest_already_converted}

  def check_budget(%IMGuestPeer{trial_credits_granted: granted}, _workspace)
      when not is_integer(granted) or granted <= 0,
      do: {:error, :im_guest_credits_exhausted}

  def check_budget(%IMGuestPeer{} = peer, workspace) do
    case remaining_trial_credits(workspace, peer.guest_user_id) do
      {:ok, credits} when credits > 0 -> {:ok, credits}
      {:ok, _zero} -> {:error, :im_guest_credits_exhausted}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Rate-limits the trial-exhausted guidance reply for a peer (at most once per
  10 minutes) so spam bursts cannot burn Photon or Telegram send quotas.
  """
  def take_exhausted_notice?(provider, peer_id)
      when provider in ~w(imessage telegram) and is_binary(peer_id) do
    now = SystemsClock.utc_now()
    cutoff = DateTime.add(now, -@exhausted_notice_interval_seconds, :second)
    normalized = normalize_peer_id(peer_id)

    {updated, _} =
      from(peer in IMGuestPeer,
        where:
          peer.provider == ^provider and peer.peer_id == ^normalized and
            (is_nil(peer.exhausted_notified_at) or peer.exhausted_notified_at < ^cutoff)
      )
      |> Repo.update_all(set: [exhausted_notified_at: now, updated_at: now])

    updated == 1
  end

  def take_exhausted_notice?(_provider, _peer_id), do: false

  @doc """
  Returns an active Magic Link claim token (`cimc_…`) for an active IM guest
  peer, reusing the peer's current unexpired token across messages and pods so
  normal chatting never invalidates links already sent to the user.
  """
  def issue_claim_token(provider, peer_id)
      when provider in ~w(imessage telegram) and is_binary(peer_id) do
    normalized = normalize_peer_id(peer_id)
    now = SystemsClock.utc_now()
    expires_at = DateTime.add(now, @claim_ttl_seconds, :second)

    result =
      Repo.transaction(fn ->
        peer =
          Repo.one(
            from(row in IMGuestPeer,
              where: row.provider == ^provider and row.peer_id == ^normalized,
              lock: "FOR UPDATE"
            )
          )

        cond do
          is_nil(peer) ->
            Repo.rollback(:not_found)

          not is_nil(peer.converted_user_id) ->
            Repo.rollback(:im_guest_already_converted)

          true ->
            reuse_or_insert_claim!(peer, now, expires_at)
        end
      end)

    case result do
      {:ok, {:reused, view}} ->
        {:ok, view}

      {:ok, {:inserted, view}} ->
        prune_expired_claims_best_effort(now, 100)
        {:ok, view}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def issue_claim_token(_provider, _peer_id), do: {:error, :not_found}

  @doc """
  Read-only preview for a Magic Link token. Never mutates state so link-preview
  crawlers and accidental GET requests cannot consume or bind a channel.
  """
  def preview_claim(token) when is_binary(token) do
    now = SystemsClock.utc_now()

    with true <- String.starts_with?(token, @claim_prefix),
         %IMGuestClaim{} = claim <- Repo.get(IMGuestClaim, token_hash(token)),
         true <- is_nil(claim.consumed_at) and DateTime.compare(claim.expires_at, now) == :gt,
         %IMGuestPeer{converted_user_id: nil} = peer <- get_peer(claim.provider, claim.peer_id) do
      {:ok,
       %{
         "status" => "valid",
         "provider" => peer.provider,
         "peer_hint" => mask_peer(peer.provider, peer.peer_id, peer.peer_label),
         "expires_at" => DateTime.to_unix(claim.expires_at)
       }}
    else
      _ -> {:error, :im_guest_claim_invalid}
    end
  end

  def preview_claim(_token), do: {:error, :im_guest_claim_invalid}

  @doc """
  Validates a claim token for an authenticated registered User before channel
  rebind. Returns `{:already_redeemed, peer, import_view}` when the same User
  repeats a completed claim.
  """
  def resolve_claim_for_redemption(_token, %{"kind" => "guest"}), do: {:error, :guest_forbidden}

  def resolve_claim_for_redemption(token, %{"id" => user_id})
      when is_binary(token) and is_binary(user_id) do
    now = SystemsClock.utc_now()

    with true <- String.starts_with?(token, @claim_prefix),
         %IMGuestClaim{} = claim <- Repo.get(IMGuestClaim, token_hash(token)),
         %IMGuestPeer{} = peer <- get_peer(claim.provider, claim.peer_id) do
      cond do
        peer.converted_user_id == user_id and
            (is_nil(claim.consumed_by_user_id) or claim.consumed_by_user_id == user_id) ->
          case GuestMode.existing_import_for_guest(peer.guest_user_id, user_id) do
            {:ok, import_view} -> {:already_redeemed, peer, import_view}
            _ -> {:error, :im_guest_claim_invalid}
          end

        not is_nil(peer.converted_user_id) ->
          {:error, :im_guest_claim_invalid}

        not is_nil(claim.consumed_at) or DateTime.compare(claim.expires_at, now) != :gt ->
          {:error, :im_guest_claim_invalid}

        true ->
          {:ok, %{claim: claim, peer: peer}}
      end
    else
      _ -> {:error, :im_guest_claim_invalid}
    end
  end

  def resolve_claim_for_redemption(_token, _user), do: {:error, :im_guest_claim_invalid}

  @doc """
  Atomically marks an IM guest peer converted to `target_user`, consumes all its
  outstanding claim tokens, and enqueues `Comma.Workers.GuestImport` to transfer
  its chat history into `target_user`'s Router chat.
  """
  def complete_conversion(provider, peer_id, %{"id" => target_user_id} = target_user)
      when provider in ~w(imessage telegram) and is_binary(peer_id) and is_binary(target_user_id) do
    if GuestMode.guest?(target_user) do
      {:error, :guest_forbidden}
    else
      normalized = normalize_peer_id(peer_id)
      now = SystemsClock.utc_now()

      Multi.new()
      |> Multi.run(:peer, fn repo, _changes ->
        peer =
          repo.one(
            from(row in IMGuestPeer,
              where: row.provider == ^provider and row.peer_id == ^normalized,
              lock: "FOR UPDATE"
            )
          )

        cond do
          is_nil(peer) ->
            {:error, :im_guest_claim_invalid}

          peer.converted_user_id == target_user_id ->
            {:error, {:already_converted, peer}}

          not is_nil(peer.converted_user_id) ->
            {:error, :im_guest_claim_invalid}

          true ->
            {:ok, peer}
        end
      end)
      |> Multi.run(:guest, fn repo, %{peer: peer} ->
        guest =
          repo.one(
            from(row in User,
              where: row.id == ^peer.guest_user_id and row.kind == "guest",
              lock: "FOR UPDATE"
            )
          )

        cond do
          is_nil(guest) ->
            {:error, :im_guest_claim_invalid}

          guest.guest_imported_into_user_id == target_user_id ->
            {:error, {:already_converted, peer}}

          not is_nil(guest.guest_imported_into_user_id) ->
            {:error, :im_guest_claim_invalid}

          true ->
            {1, _} =
              from(row in User, where: row.id == ^guest.id)
              |> repo.update_all(
                set: [guest_imported_into_user_id: target_user_id, updated_at: now]
              )

            {1, _} =
              from(row in IMGuestPeer,
                where: row.provider == ^provider and row.peer_id == ^normalized
              )
              |> repo.update_all(
                set: [converted_user_id: target_user_id, converted_at: now, updated_at: now]
              )

            from(row in IMGuestClaim,
              where: row.guest_user_id == ^guest.id and is_nil(row.consumed_at)
            )
            |> repo.update_all(set: [consumed_at: now, consumed_by_user_id: target_user_id])

            {:ok, guest}
        end
      end)
      |> Multi.merge(fn %{guest: guest} ->
        GuestMode.enqueue_guest_import_multi(guest.id, target_user_id)
      end)
      |> Repo.transaction()
      |> case do
        {:ok, %{peer: peer, comma_operation_row: operation}} ->
          revoke_trial_grant_best_effort(peer)
          {:ok, GuestMode.public_import_view(operation)}

        {:error, _step, {:already_converted, peer}, _changes} ->
          GuestMode.existing_import_for_guest(peer.guest_user_id, target_user_id)

        {:error, _step, reason, _changes} ->
          {:error, reason}
      end
    end
  end

  def complete_conversion(_provider, _peer_id, _target_user),
    do: {:error, :im_guest_claim_invalid}

  @doc "Bounded cleanup of expired IM guest claim and entry tokens."
  def prune_expired_claims do
    now = SystemsClock.utc_now()
    prune_expired_claims_batch(now, 1000)
    prune_expired_entry_tokens_batch(now, 1000)
    :ok
  end

  @doc "Human-friendly masked identifier for public claim previews."
  def mask_peer("telegram", _peer_id, label) when is_binary(label) and label != "" do
    "@" <> String.trim_leading(String.trim(label), "@")
  end

  def mask_peer("telegram", peer_id, _label) do
    tail = String.slice(peer_id, -4, 4)
    "Telegram ***" <> tail
  end

  def mask_peer("imessage", peer_id, _label) do
    case String.split(peer_id, "@", parts: 2) do
      [local, domain] ->
        prefix = String.slice(local, 0, min(2, String.length(local)))
        prefix <> "***@" <> domain

      _phone ->
        digits = String.trim(peer_id)

        if String.length(digits) > 6 do
          String.slice(digits, 0, 2) <> "***" <> String.slice(digits, -4, 4)
        else
          "***" <> String.slice(digits, -2, 2)
        end
    end
  end

  ## Internals

  defp reuse_peer(%IMGuestPeer{converted_user_id: user_id}, _attrs) when is_binary(user_id),
    do: {:error, :im_guest_already_converted}

  defp reuse_peer(%IMGuestPeer{} = peer, attrs) do
    peer = maybe_update_peer_metadata(peer, attrs)

    with {:ok, user} <- Accounts.get_user(peer.guest_user_id),
         {:ok, workspace} <- ensure_active_guest_workspace(peer.guest_workspace_id) do
      maybe_issue_trial_credits(workspace, peer)
      {:ok, %{peer: peer, user: user, workspace: workspace, created?: false}}
    end
  end

  defp create_peer(provider, peer_id, attrs) do
    is_premium = attrs["is_premium"] == true
    locale = normalize_locale(attrs["locale"]) || "en"

    result =
      Repo.transaction(fn ->
        policy = lock_policy!()

        case get_peer(provider, peer_id) do
          %IMGuestPeer{} = existing ->
            {:existing, existing}

          nil ->
            entry_verified = provider == "telegram" and telegram_entry_verified?(peer_id)
            trial_credits = trial_credits_for_peer(policy, provider, is_premium, entry_verified)

            cond do
              not GuestMode.im_channel_available?(policy, provider) ->
                Repo.rollback(:im_guest_disabled)

              provider == "telegram" and policy["telegram_require_entry_token"] == true and
                  not entry_verified ->
                Repo.rollback(:im_guest_entry_token_required)

              trial_credits <= 0 ->
                Repo.rollback(:im_guest_disabled)

              im_created_last_hour(provider) >= policy["im_hourly_creation_limit"] ->
                Repo.rollback(:im_guest_hourly_limit)

              im_created_today() >= policy["im_daily_creation_limit"] ->
                Repo.rollback(:im_guest_daily_limit)

              daily_budget_exceeded?(policy, provider, entry_verified, trial_credits) ->
                Repo.rollback(:im_guest_daily_budget_exceeded)

              true ->
                user = GuestMode.insert_im_guest_user!()

                case Workspaces.create_guest_for_user(user.id, policy["salix_tenant_id"]) do
                  {:ok, workspace} ->
                    peer =
                      %IMGuestPeer{}
                      |> IMGuestPeer.changeset(%{
                        provider: provider,
                        peer_id: peer_id,
                        guest_user_id: user.id,
                        guest_workspace_id: workspace["id"],
                        transport: attrs["transport"] || default_transport(provider),
                        chat_guid: attrs["chat_guid"],
                        agent_user_id: attrs["agent_user_id"],
                        peer_label: attrs["peer_label"],
                        locale: locale,
                        is_premium: is_premium,
                        entry_verified: entry_verified,
                        trial_credits_granted: trial_credits
                      })
                      |> Repo.insert!()

                    {:created, peer, user.id, workspace["id"]}

                  {:error, reason} ->
                    Repo.rollback(reason)
                end
            end
        end
      end)

    case result do
      {:ok, {:existing, existing}} ->
        record_admit_telemetry(provider, peer_lane(existing), reuse_peer(existing, attrs))

      {:ok, {:created, peer, user_id, workspace_id}} ->
        outcome =
          with {:ok, user} <- Accounts.get_user(user_id),
               {:ok, workspace} <- ensure_active_guest_workspace(workspace_id),
               :ok <- maybe_issue_trial_credits(workspace, peer) do
            {:ok, %{peer: peer, user: user, workspace: workspace, created?: true}}
          end

        record_admit_telemetry(provider, peer_lane(peer), outcome)

      {:error, reason} ->
        lane =
          if provider == "telegram" do
            if telegram_entry_verified?(peer_id), do: "verified", else: "organic"
          else
            "imessage"
          end

        record_admit_telemetry(provider, lane, {:error, reason})
    end
  end

  defp peer_lane(%IMGuestPeer{provider: "telegram", entry_verified: true}), do: "verified"
  defp peer_lane(%IMGuestPeer{provider: "telegram"}), do: "organic"
  defp peer_lane(_peer), do: "imessage"

  defp record_admit_telemetry(provider, lane, {:ok, %{created?: true}} = result) do
    CommaProduct.Telemetry.emit_im_guest_admit(provider, lane, "created")

    Logger.info("im_guest_admit",
      event: "im_guest_admit",
      provider: provider,
      lane: lane,
      outcome: "created"
    )

    result
  end

  defp record_admit_telemetry(provider, lane, {:ok, %{created?: false}} = result) do
    CommaProduct.Telemetry.emit_im_guest_admit(provider, lane, "reused")
    result
  end

  defp record_admit_telemetry(provider, lane, {:error, reason} = result) do
    outcome =
      case reason do
        :im_guest_already_converted -> "already_converted"
        :im_guest_disabled -> "disabled"
        :im_guest_entry_token_required -> "entry_required"
        :im_guest_hourly_limit -> "hourly_limit"
        :im_guest_daily_limit -> "daily_limit"
        :im_guest_daily_budget_exceeded -> "budget_exceeded"
        :workspace_provisioning_busy -> "busy"
        _ -> "error"
      end

    CommaProduct.Telemetry.emit_im_guest_admit(provider, lane, outcome)

    Logger.info("im_guest_admit",
      event: "im_guest_admit",
      provider: provider,
      lane: lane,
      outcome: outcome
    )

    result
  end

  defp ensure_active_guest_workspace(workspace_id, attempts_left \\ @convergence_busy_retries) do
    case Workspaces.get(workspace_id) do
      {:ok, %{"status" => "active"} = workspace} ->
        {:ok, workspace}

      {:ok, %{"status" => "provisioning"}} ->
        with {:ok, operation_id} <- latest_workspace_operation_id(workspace_id),
             {:ok, _op} <- run_convergence(operation_id),
             {:ok, %{"status" => "active"} = workspace} <- Workspaces.get(workspace_id) do
          {:ok, workspace}
        else
          {:busy, _seconds} when attempts_left > 0 ->
            SystemsRuntime.Proc.sleep(@convergence_busy_sleep_ms)
            ensure_active_guest_workspace(workspace_id, attempts_left - 1)

          {:busy, _seconds} ->
            {:error, :workspace_provisioning_busy}

          {:error, reason} ->
            {:error, reason}

          _other ->
            {:error, :workspace_provisioning_failed}
        end

      {:ok, _other} ->
        {:error, :workspace_unavailable}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp run_convergence(operation_id) do
    case Comma.Workers.WorkspaceConvergence.run(operation_id) do
      {:ok, op} -> {:ok, op}
      {:complete, op} -> {:ok, op}
      other -> other
    end
  end

  defp latest_workspace_operation_id(workspace_id) do
    case Repo.one(
           from(op in ExternalOperation,
             where:
               op.owner_type == "workspace" and op.operation_type == "workspace_convergence" and
                 op.owner_id == ^workspace_id,
             order_by: [desc: op.generation, desc: op.inserted_at],
             limit: 1,
             select: op.operation_id
           )
         ) do
      id when is_binary(id) -> {:ok, id}
      nil -> {:error, :workspace_operation_not_found}
    end
  end

  defp maybe_issue_trial_credits(_workspace, %IMGuestPeer{trial_credits_granted: granted})
       when not is_integer(granted) or granted <= 0,
       do: :ok

  defp maybe_issue_trial_credits(
         %{"billing_account_id" => account_id} = workspace,
         %IMGuestPeer{} = peer
       )
       when is_binary(account_id) and account_id != "" do
    repo = BillingCore.Repo
    grant_id = trial_grant_id(peer.guest_user_id)
    now = SystemsClock.utc_now()

    case repo.transaction(fn ->
           existing =
             Ecto.Adapters.SQL.query!(
               repo,
               "SELECT id FROM credit_grants WHERE id = $1 LIMIT 1",
               [grant_id]
             ).rows

           if existing == [] do
             case BillingCore.Accounts.verify_account(%{
                    repo: repo,
                    billing_account_id: account_id,
                    required_surface: "comma",
                    product_owner_type: "workspace",
                    product_owner_id: workspace["id"],
                    enforce_product_owner_identity: true
                  }) do
               :ok -> :ok
               {:error, reason} -> repo.rollback(reason)
             end

             case BillingCore.Credits.issue_grant(%{
                    repo: repo,
                    id: grant_id,
                    billing_account_id: account_id,
                    idempotency_key: "comma:im_guest:#{peer.provider}:#{peer.peer_id}",
                    source_type: "comma_im_guest_trial",
                    source_id: peer.guest_user_id,
                    credits: peer.trial_credits_granted,
                    valid_from: now,
                    expires_at: nil,
                    now: now,
                    policy: @trial_grant_policy,
                    metadata: %{
                      "surface" => "comma",
                      "reason" => "im_guest_trial",
                      "provider" => peer.provider
                    }
                  }) do
               {:ok, _} -> :ok
               {:error, reason} -> repo.rollback(reason)
             end
           else
             :ok
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_issue_trial_credits(_workspace, _peer), do: {:error, :billing_account_missing}

  defp revoke_trial_grant_best_effort(%IMGuestPeer{trial_credits_granted: granted})
       when not is_integer(granted) or granted <= 0,
       do: :ok

  defp revoke_trial_grant_best_effort(%IMGuestPeer{} = peer) do
    with {:ok, workspace} <- Workspaces.get(peer.guest_workspace_id),
         {:ok, remaining} when remaining > 0 <-
           remaining_trial_credits(workspace, peer.guest_user_id) do
      case BillingCore.Credits.reduce_grant(%{
             repo: BillingCore.Repo,
             billing_account_id: workspace["billing_account_id"],
             credit_grant_id: trial_grant_id(peer.guest_user_id),
             credits: remaining,
             idempotency_key: "comma:im_guest:converted:#{peer.guest_user_id}",
             source_type: "im_guest_converted",
             source_event_id: peer.guest_user_id,
             reason: "im_guest_converted"
           }) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "im_guest_trial_grant_revoke_failed guest_user_id=#{peer.guest_user_id} reason=#{inspect(reason)}"
          )

          :ok
      end
    else
      {:ok, _zero} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "im_guest_trial_grant_lookup_failed guest_user_id=#{peer.guest_user_id} reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  defp reuse_or_insert_claim!(peer, now, expires_at) do
    existing =
      Repo.one(
        from(row in IMGuestClaim,
          where:
            row.guest_user_id == ^peer.guest_user_id and is_nil(row.consumed_at) and
              row.expires_at > ^now and not is_nil(row.claim_nonce),
          order_by: [desc: row.inserted_at],
          limit: 1
        )
      )

    case reusable_claim_token(existing, peer.guest_user_id) do
      {:ok, token, claim} ->
        refresh_cutoff = DateTime.add(now, @claim_refresh_threshold_seconds, :second)

        effective_expires_at =
          if DateTime.compare(claim.expires_at, refresh_cutoff) == :lt do
            claim
            |> Ecto.Changeset.change(%{expires_at: expires_at})
            |> Repo.update!()

            expires_at
          else
            claim.expires_at
          end

        {:reused, %{"token" => token, "expires_at" => DateTime.to_unix(effective_expires_at)}}

      :none ->
        {nonce, token} = mint_claim_token(peer.guest_user_id)

        %IMGuestClaim{}
        |> IMGuestClaim.changeset(%{
          token_hash: token_hash(token),
          claim_nonce: nonce,
          provider: peer.provider,
          peer_id: peer.peer_id,
          guest_user_id: peer.guest_user_id,
          expires_at: expires_at,
          inserted_at: now
        })
        |> Repo.insert!()

        prune_excess_claims!(peer.guest_user_id)

        {:inserted, %{"token" => token, "expires_at" => DateTime.to_unix(expires_at)}}
    end
  end

  defp reusable_claim_token(%IMGuestClaim{claim_nonce: nonce} = claim, guest_user_id)
       when is_binary(nonce) and byte_size(nonce) > 0 do
    case derive_claim_token(guest_user_id, nonce) do
      {:ok, token} ->
        if token_hash(token) == claim.token_hash, do: {:ok, token, claim}, else: :none

      :error ->
        :none
    end
  end

  defp reusable_claim_token(_claim, _guest_user_id), do: :none

  defp mint_claim_token(guest_user_id) do
    nonce = SystemsRuntime.Proc.random_bytes(16)

    case derive_claim_token(guest_user_id, nonce) do
      {:ok, token} ->
        {nonce, token}

      :error ->
        {nil,
         @claim_prefix <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)}
    end
  end

  defp derive_claim_token(guest_user_id, nonce) do
    case claim_signing_secret() do
      secret when is_binary(secret) and secret != "" ->
        mac =
          :crypto.mac(
            :hmac,
            :sha256,
            secret,
            "comma:im_guest_claim:v1:" <> guest_user_id <> ":" <> nonce
          )

        {:ok, @claim_prefix <> Base.url_encode64(mac, padding: false)}

      _ ->
        :error
    end
  end

  defp claim_signing_secret do
    auth = SystemsRuntime.get_env(:comma_core, :auth, [])
    auth[:secret] || auth[:rate_limit_secret]
  end

  defp maybe_update_peer_metadata(peer, attrs) do
    changes =
      %{}
      |> maybe_put_change(:chat_guid, attrs["chat_guid"], peer.chat_guid)
      |> maybe_put_change(:agent_user_id, attrs["agent_user_id"], peer.agent_user_id)
      |> maybe_put_change(:peer_label, attrs["peer_label"], peer.peer_label)

    if map_size(changes) == 0 do
      peer
    else
      peer |> Ecto.Changeset.change(changes) |> Repo.update!()
    end
  end

  defp maybe_put_change(acc, _key, nil, _current), do: acc
  defp maybe_put_change(acc, _key, "", _current), do: acc
  defp maybe_put_change(acc, _key, val, val), do: acc
  defp maybe_put_change(acc, key, val, _current), do: Map.put(acc, key, val)

  defp prune_excess_claims!(guest_user_id) do
    keep_hashes =
      Repo.all(
        from(row in IMGuestClaim,
          where: row.guest_user_id == ^guest_user_id and is_nil(row.consumed_at),
          order_by: [desc: row.inserted_at],
          limit: @max_active_claims_per_guest,
          select: row.token_hash
        )
      )

    if keep_hashes != [] do
      Repo.delete_all(
        from(row in IMGuestClaim,
          where:
            row.guest_user_id == ^guest_user_id and is_nil(row.consumed_at) and
              row.token_hash not in ^keep_hashes
        )
      )
    end
  end

  defp prune_expired_claims_best_effort(now, limit) do
    prune_expired_claims_batch(now, limit)
    :ok
  rescue
    _ -> :ok
  end

  defp prune_expired_entry_tokens_best_effort(now, limit) do
    prune_expired_entry_tokens_batch(now, limit)
    :ok
  rescue
    _ -> :ok
  end

  defp prune_expired_claims_batch(now, limit) do
    Repo.query!(
      """
      DELETE FROM comma_im_guest_claims
      WHERE token_hash IN (
        SELECT token_hash FROM comma_im_guest_claims
        WHERE expires_at < $1
        ORDER BY expires_at
        LIMIT $2
        FOR UPDATE SKIP LOCKED
      )
      """,
      [now, limit]
    )
  end

  defp prune_expired_entry_tokens_batch(now, limit) do
    entry_cutoff = DateTime.add(now, -@entry_verified_ttl_seconds, :second)

    Repo.query!(
      """
      DELETE FROM comma_im_guest_entry_tokens
      WHERE token_hash IN (
        SELECT token_hash FROM comma_im_guest_entry_tokens
        WHERE (claimed_at IS NULL AND expires_at < $1)
           OR (claimed_at IS NOT NULL AND claimed_at < $2)
        ORDER BY expires_at
        LIMIT $3
        FOR UPDATE SKIP LOCKED
      )
      """,
      [now, entry_cutoff, limit]
    )
  end

  defp lock_policy! do
    columns = ~w(
      enabled salix_tenant_id daily_creation_limit tenant_concurrency
      session_ttl_seconds pow_difficulty revision
      im_enabled imessage_guest_enabled telegram_guest_enabled im_pause_existing_when_disabled
      im_daily_creation_limit im_hourly_creation_limit
      im_trial_credits telegram_trial_credits telegram_verified_trial_credits
      telegram_premium_trial_credits imessage_daily_budget_credits
      telegram_daily_budget_credits telegram_verified_daily_budget_credits
      telegram_require_entry_token
    )

    %{rows: [row]} =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT #{Enum.join(columns, ", ")} FROM comma_guest_policy WHERE id = 1 FOR UPDATE",
        []
      )

    columns |> Enum.zip(row) |> Map.new()
  end

  defp trial_credits_for_peer(policy, "telegram", is_premium, entry_verified) do
    organic = policy["telegram_trial_credits"] || 0

    verified =
      if entry_verified,
        do: policy["telegram_verified_trial_credits"] || organic,
        else: 0

    premium =
      if is_premium,
        do: policy["telegram_premium_trial_credits"] || organic,
        else: 0

    Enum.max([organic, verified, premium])
  end

  defp trial_credits_for_peer(policy, _imessage, _is_premium, _entry_verified),
    do: policy["im_trial_credits"] || 0

  defp daily_budget_exceeded?(policy, "imessage", _entry_verified, trial_credits) do
    budget = policy["imessage_daily_budget_credits"] || 0
    im_budget_granted_today("imessage", nil) + trial_credits > budget
  end

  defp daily_budget_exceeded?(policy, "telegram", true, trial_credits) do
    budget = policy["telegram_verified_daily_budget_credits"] || 0
    im_budget_granted_today("telegram", true) + trial_credits > budget
  end

  defp daily_budget_exceeded?(policy, "telegram", false, trial_credits) do
    budget = policy["telegram_daily_budget_credits"] || 0
    im_budget_granted_today("telegram", false) + trial_credits > budget
  end

  defp im_created_today do
    day_start =
      SystemsClock.utc_now()
      |> DateTime.to_date()
      |> DateTime.new!(~T[00:00:00], "Etc/UTC")

    Repo.one(
      from(peer in IMGuestPeer,
        where: peer.inserted_at >= ^day_start,
        select: count(peer.guest_user_id)
      )
    )
  end

  defp im_created_last_hour(provider) do
    hour_ago = DateTime.add(SystemsClock.utc_now(), -3_600, :second)

    Repo.one(
      from(peer in IMGuestPeer,
        where: peer.provider == ^provider and peer.inserted_at >= ^hour_ago,
        select: count(peer.guest_user_id)
      )
    )
  end

  defp im_budget_granted_today(provider, entry_verified) do
    day_start =
      SystemsClock.utc_now()
      |> DateTime.to_date()
      |> DateTime.new!(~T[00:00:00], "Etc/UTC")

    query =
      from(peer in IMGuestPeer,
        where: peer.provider == ^provider and peer.inserted_at >= ^day_start,
        select: coalesce(sum(peer.trial_credits_granted), 0)
      )

    query =
      if is_boolean(entry_verified) do
        from(peer in query, where: peer.entry_verified == ^entry_verified)
      else
        query
      end

    Repo.one(query)
    |> case do
      %Decimal{} = dec -> Decimal.to_integer(dec)
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  defp advance_window(nil, _count, now, _seconds), do: {now, 1}

  defp advance_window(started_at, count, now, seconds) do
    if DateTime.diff(now, started_at, :second) >= seconds do
      {now, 1}
    else
      {started_at, (count || 0) + 1}
    end
  end

  defp normalize_locale("zh" <> _), do: "zh"
  defp normalize_locale("en" <> _), do: "en"
  defp normalize_locale(_), do: nil

  defp trial_grant_id(guest_user_id), do: "grant_comma_im_guest_" <> guest_user_id
  defp default_transport("imessage"), do: "photon"
  defp default_transport("telegram"), do: "bot"
  defp token_hash(token), do: :crypto.hash(:sha256, token)
  defp normalize_peer_id(value), do: value |> to_string() |> String.trim()
end
