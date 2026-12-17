defmodule SalixWeb.StationProfiles do
  @moduledoc """
  The workspace's accounts a station runs Claude and Codex with, and, for a
  Workload's station, the platform's `worker` model (`SalixWeb.StationLLM`).

  Two stations are lent the accounts: a Workload's station, and a member's
  device station (a Connector run that proved a station with
  `relay_register`, such as the desktop app's station for one workspace).
  A device station is lent them while its owner may enroll a station in the
  Group (`SalixStore.StationMembers.enroller?/3`: any role but a read-only
  one). Otherwise it is sent no profiles and refused every `share.*`.
  A coding Task that selected an account receives only that account.

  Salix lends them as another station lends its shares (the station's share
  protocol, `systems/station/src/share`): it sends their profiles when the
  station connects (`station_profiles`), and the station asks it, over the
  same connection, for what it lends: `share.lend` (a subscription's
  short-lived token, for each process it starts; a Codex one with the
  `revision` a borrower names as `rejected` when the provider refused it),
  `share.get`,
  `share.version` and `share.status`. An API key's profile carries its key.
  A subscription's login stays with Salix, which renews it. The platform
  model's profile carries a key of the station's connection, never the
  platform's own.
  """

  alias SalixAgent.{AccountPool, SubscriptionStore}

  @doc """
  The profiles the station of `connection` (its `tenant_id`, `group_id`,
  `device_id` and `connector_run_id`) uses, as the share protocol has them:
  the workspace's accounts, and the platform's `worker` model when it is
  configured for Codex (`SalixWeb.StationLLM`). A connection with an
  `owner_user_id` is a member's device station: it gets the accounts only,
  and none when its owner is not lent them.

  The station replaces what it was lent with this list, so a profile left out
  is taken away. When the connection's authorization, the accounts, the
  platform model or its plan cannot be read, this returns `{:error, reason}`
  and nothing is sent: the station keeps what it has. So does a member or
  VMM Host approval (`SalixStore.StationMembers`) that cannot be read now.
  """
  def profiles(%{tenant_id: tenant} = connection) do
    case authorized(connection) do
      {:ok, owner} ->
        with {:ok, accounts} <- accounts(connection, owner),
             {:ok, platform} <- platform_lent(connection),
             do: {:ok, Enum.map(accounts, &share(tenant, &1)) ++ platform}

      {:error, :not_lent} ->
        {:ok, []}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Whether a sandbox running default Codex in `tenant` runs on the platform's
  `worker` model rather than a workspace Codex subscription: true when
  `SalixWeb.StationLLM.tier/0` is configured and no enabled workspace Codex
  account is lent to the sandbox (respecting a pinned `account_id`).
  """
  def sandbox_codex_platform?(tenant, account_id \\ nil) do
    with {:ok, %{"station_runtime" => "codex"}} <- SalixWeb.StationLLM.tier(),
         {:ok, accounts} <- SubscriptionStore.station_accounts(tenant, account_id) do
      not Enum.any?(accounts, &(runtime(&1) == "codex"))
    else
      _ -> false
    end
  end

  @doc """
  What the profiles a station of `tenant` is sent are, by the profile id the
  station names them with (`share_id/2`): `%{"kind" => "subscription" |
  "api_key", "source" => source}` for a workspace account, `%{"kind" =>
  "platform"}` for the platform's `worker` model. A station's usage names the
  account of a model call with this id (`task.history`, `accounts`). Every
  account of the workspace is named, also one no station is sent now (signed
  out, turned off): a Task may have run on it before.
  """
  def account_kinds(tenant) do
    platform = %{platform_id(tenant) => %{"kind" => "platform"}}

    case SubscriptionStore.account_labels(tenant) do
      {:ok, accounts} ->
        Enum.reduce(accounts, platform, fn account, kinds ->
          kind = if account["credential"] == "subscription", do: "subscription", else: "api_key"

          said =
            if is_binary(account["source"]),
              do: %{"kind" => kind, "source" => account["source"]},
              else: %{"kind" => kind}

          Map.put(kinds, share_id(tenant, account["id"]), said)
        end)

      _ ->
        platform
    end
  end

  # The authorization snapshot owns the account restriction. Never re-read a
  # stable Device here: a later generation may have a different account.
  # Any Workload running on a member-owned Agent VMM Host (`provider: "agent_vmm"`)
  # or a `group_station` without an explicit platform provider MUST have explicit
  # product approval (`vmm_host_accounts/2`, fail-closed) before receiving
  # tenant LLM accounts; an approval that cannot be read now is an error, not a
  # refusal. Platform-hosted L4ES coding sandboxes
  # (`owner: "coding_task", provider: "l4es"`) retain their assigned account scope.
  defp accounts(%{tenant_id: tenant, group_id: group} = connection, owner)
       when is_binary(tenant) and is_binary(group) do
    if is_binary(Map.get(connection, :owner_user_id)) or platform_managed_workload?(owner) do
      do_accounts(tenant, owner)
    else
      case SalixStore.StationMembers.vmm_host_accounts(tenant, group) do
        {:ok, true} -> do_accounts(tenant, owner)
        {:ok, false} -> {:ok, []}
        {:error, _} = error -> error
      end
    end
  end

  defp accounts(%{tenant_id: tenant}, owner), do: do_accounts(tenant, owner)

  # Platform-managed compute workloads (L4ES coding sandboxes and Cloudflare
  # default Cloud VMs) run on platform infrastructure and retain workspace/assigned
  # account scope. Member-owned Agent VMM Hosts (`provider: "agent_vmm"`) and
  # unmanaged non-device connections require explicit product authorization.
  defp platform_managed_workload?(%{"provider" => provider})
       when provider in ["l4es", "cloudflare"],
       do: true

  defp platform_managed_workload?(_owner), do: false

  defp do_accounts(tenant, %{"owner" => "coding_task", "account_id" => id}),
    do: SubscriptionStore.station_accounts(tenant, id)

  defp do_accounts(tenant, _owner), do: SubscriptionStore.station_accounts(tenant)

  @doc "Sends the station of `connection` the profiles it uses."
  def push(%{connector_run_id: run} = connection) do
    with {:ok, profiles} <- profiles(connection),
         {:ok, _} <-
           SalixEnv.Connector.Live.request(run, "station_profiles", %{"profiles" => profiles},
             timeout: 20_000
           ),
         do: :ok
  end

  @doc "What the station of `connection` asks of a profile it uses (`share.*`)."
  def handle(%{} = connection, "share." <> _ = method, %{"id" => id} = params)
      when is_binary(id) do
    case authorized(connection) do
      {:ok, owner} -> handle(connection, owner, method, params)
      {:error, _} -> {:error, "this station is not lent the workspace's accounts"}
    end
  end

  def handle(_connection, _method, _params), do: {:error, "bad share request"}

  @doc false
  def handle(%{tenant_id: tenant} = connection, owner, method, %{"id" => id} = params) do
    if id == platform_id(tenant),
      do: handle_platform(connection, method),
      else: handle_account(connection, owner, method, id, params)
  end

  # `{:error, :not_lent}`: the owner is not lent the accounts. Any other error:
  # that cannot be read now, or the connection is not proved current now (it
  # changed, or the read failed).
  defp authorized(%{owner_user_id: owner, tenant_id: tenant, group_id: group} = connection) do
    case SalixStore.StationMembers.device_accounts(tenant, group, owner) do
      {:ok, true} -> SalixEnv.StationConnection.authorize(connection)
      {:ok, false} -> {:error, :not_lent}
      {:error, _} = error -> error
    end
  end

  defp authorized(connection), do: SalixEnv.StationConnection.authorize(connection)

  defp handle_platform(connection, method) do
    case platform_lent(connection) do
      {:ok, [shared]} -> answer_platform(method, shared)
      {:ok, []} -> {:error, "this station does not share that"}
      {:error, _} -> {:error, "the platform model is unavailable"}
    end
  end

  defp handle_account(connection, owner, method, id, params) do
    tenant = connection.tenant_id

    with {:ok, accounts} <- accounts(connection, owner),
         %{} = account <-
           Enum.find(accounts, &(share_id(tenant, &1["id"]) == id)) ||
             {:error, "this station does not share that"} do
      answer(tenant, method, account, params)
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, _} -> {:error, "the accounts are unavailable"}
    end
  end

  # The platform's model, lent as a profile of an endpoint here whose key is a
  # token of this station's Workload generation: a reconnect keeps the key, so
  # the version changes only with the model or the generation. Only a
  # Workload's station is lent it.
  #
  # `{:ok, []}` only when it is not lent as configured (these reasons). Any
  # other failure, such as a store or billing read that did not answer while
  # nodes restart, is `{:error, reason}`: the station keeps the profile it has.
  @platform_not_lent [
    :platform_model_unconfigured,
    :platform_model_unavailable,
    :platform_model_not_responses,
    :platform_model_not_in_plan,
    :invalid_model_configuration,
    :invalid_platform_models
  ]

  defp platform_lent(%{owner_user_id: _member}), do: {:ok, []}

  defp platform_lent(%{tenant_id: tenant} = connection) do
    with {:ok, %{"station_runtime" => runtime} = template} <-
           SalixWeb.StationLLM.tier(connection),
         {:ok, token} <-
           SalixWeb.StationLLM.token(connection) do
      name = template["name"]

      {:ok,
       [
         %{
           "id" => platform_id(tenant),
           "version" =>
             :erlang.phash2(
               {template["model"], connection[:workload_id], connection[:workload_generation]}
             ),
           "name" => name,
           "profile" => %{
             "name" => name,
             "runtime" => runtime,
             "credential" => "api_key",
             "source" => "custom",
             "endpoint" =>
               String.trim_trailing(SalixWeb.Application.public_base_url(), "/") <>
                 SalixWeb.StationLLM.base_path(),
             "protocol" => template["provider_config"]["protocol"],
             "model" => template["model"],
             "models" => [template["model"]],
             "key" => token
           }
         }
       ]}
    else
      {:error, reason} when reason in @platform_not_lent -> {:ok, []}
      {:error, _} = error -> error
      {:ok, _template} -> {:ok, []}
    end
  end

  defp platform_id(tenant), do: share_id(tenant, "platform:worker")

  defp answer_platform("share.get", shared),
    do: {:ok, Map.merge(Map.take(shared, ~w(version profile)), %{"allow" => nil})}

  defp answer_platform("share.version", shared), do: {:ok, %{"version" => shared["version"]}}
  defp answer_platform("share.status", _shared), do: {:ok, %{"check" => nil, "quota" => nil}}
  defp answer_platform("share.lend", _shared), do: {:error, "only a subscription is lent"}
  defp answer_platform(method, _shared), do: {:error, "unknown share request #{method}"}

  defp answer(tenant, "share.get", account, _params) do
    shared = share(tenant, account)
    {:ok, Map.merge(Map.take(shared, ~w(version profile email)), %{"allow" => nil})}
  end

  defp answer(_tenant, "share.version", account, _params),
    do: {:ok, %{"version" => version(account)}}

  defp answer(_tenant, "share.status", _account, _params),
    do: {:ok, %{"check" => nil, "quota" => nil}}

  # `rejected`: the `revision` of a token lent before that the provider
  # refused (a sandbox's Codex answered 401). The login is renewed once for
  # every borrower that reports the same revision; a renewal the provider
  # refuses marks the account for sign-in.
  defp answer(tenant, "share.lend", %{"credential" => "subscription"} = account, params) do
    runtime = runtime(account)
    rejected = if is_binary(params["rejected"]), do: params["rejected"]

    case AccountPool.runtime_access(tenant, account["id"], runtime, rejected) do
      {:ok, access} ->
        {:ok, lent(tenant, runtime, account["id"], access)}

      {:error, _} ->
        # A renewal in flight holds `login` with a deadline; one refused leaves none.
        case SubscriptionStore.get(tenant, account["id"]) do
          {:ok, %{"status" => "login"} = record}
          when not is_map_key(record, "refresh_deadline") ->
            {:error, signed_out()}

          {:ok, %{"status" => "login", "refresh_deadline" => nil}} ->
            {:error, signed_out()}

          _ ->
            {:error, "the account cannot be lent now"}
        end
    end
  end

  defp answer(_tenant, "share.lend", _account, _params),
    do: {:error, "only a subscription is lent"}

  defp answer(_tenant, method, _account, _params),
    do: {:error, "unknown share request #{method}"}

  defp signed_out, do: "the subscription was signed out; sign in to it again in Settings"

  defp lent(_tenant, "claude", _id, access),
    do: %{
      "runtime" => "claude",
      "token" => access["access_token"],
      "expiresAt" => access["expires_at"] * 1_000
    }

  # Codex reads its plan from the ID token beside the access token.
  defp lent(tenant, "codex", id, access) do
    id_token =
      with {:ok, record} <- SubscriptionStore.get(tenant, id),
           {:ok, credentials} <- SubscriptionStore.open(tenant, id, record["credentials"]) do
        credentials["id_token"]
      else
        _ -> nil
      end

    %{
      "runtime" => "codex",
      "tokens" => %{
        "id_token" => id_token,
        "access_token" => access["access_token"],
        "account_id" => access["chatgpt_account_id"]
      },
      "expiresAt" => access["expires_at"] * 1_000,
      "revision" => access["credential_revision"]
    }
  end

  defp share(tenant, account) do
    %{
      "id" => share_id(tenant, account["id"]),
      "version" => version(account),
      "name" => account["name"] || account["email"] || account["source"],
      "profile" => profile(tenant, account),
      "email" => account["email"]
    }
  end

  defp profile(tenant, account) do
    %{
      "name" => account["name"] || account["email"] || account["source"],
      "runtime" => runtime(account),
      "credential" => account["credential"],
      "source" => account["source"],
      "endpoint" => account["endpoint"],
      "protocol" => account["protocol"],
      "model" => account["model"],
      # What the station may run on it (its Tasks' `task_models`).
      "models" => SalixAgent.AccountPool.profile_models(account),
      "disabled_models" => account["disabled_models"],
      "key" => key(tenant, account)
    }
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp key(tenant, %{"credential" => "api_key"} = account) do
    case SubscriptionStore.open(tenant, account["id"], account["credentials"]) do
      {:ok, %{"api_key" => key}} when is_binary(key) and key != "" -> key
      _ -> nil
    end
  end

  defp key(_tenant, _account), do: nil

  defp runtime(account), do: SalixAgent.Sandboxes.account_runtime(account)

  # The share's id: of this account, in this tenant, as the share protocol spells one.
  defp share_id(tenant, account_id) do
    digest =
      :crypto.hash(:sha256, tenant <> ":" <> account_id)
      |> Base.encode32(case: :lower, padding: false)

    "sh-" <> binary_part(digest, 0, 24)
  end

  # A station takes a profile again when this changes: the account's version does on each edit.
  defp version(account), do: :erlang.phash2(account["version"])
end
