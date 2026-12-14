defmodule SalixStore.OAuth.LarkSuite.ScopeCatalog do
  @moduledoc """
  Single source of truth for Feishu and Lark permission scopes.

  Each entry declares:

    * `:name` — the exact open-platform scope string
    * `:identity` — `:user` (user_access_token only), `:tenant` (app/bot token
      only), or `:both` (available to both user and tenant identities)
    * `:status` — `:active` or `:retired`
    * `:replacement` — active replacement scope when retired, or `nil`
    * `:capability` — logical capability bucket (e.g. `:core`, `:docs_read`,
      `:docs_write`, `:tables_read`, `:meetings_read`, `:calendar`,
      `:directory_read`, `:im_read`, `:im_speak`, `:routine`, `:bot`,
      `:extended`)

  All downstream user-scope lists (OAuth adapters, RFC 8628 device sign-in,
  QR app registration, CFT permission batch-import presets, 99991679 missing
  scope guidance, and agent authorization gating) derive from this catalog.
  """

  @type identity :: :user | :tenant | :both
  @type status :: :active | :retired
  @type entry :: %{
          name: String.t(),
          identity: identity(),
          status: status(),
          replacement: String.t() | nil,
          capability: atom()
        }

  # Frozen 138-scope default user sign-in baseline (deliberately excludes
  # `im:message` so older tenant apps that have not enabled user-identity
  # `im:message` never hit error 20027 when `/application/v6/scopes` is
  # unreachable or reports `im:message` as unavailable).
  @baseline_user_scopes ~w(
    vc:meeting.search:read
    vc:meeting.meetingevent:read
    vc:record:readonly
    vc:note:read
    minutes:minutes:readonly
    minutes:minutes.basic:read
    minutes:minutes.artifacts:read
    minutes:minutes.search:read
    minutes:minutes.media:export
    docx:document:readonly
    search:docs:read
    wiki:wiki
    wiki:wiki:readonly
    wiki:node:read
    wiki:node:retrieve
    wiki:space:read
    wiki:space:retrieve
    drive:drive
    drive:drive:readonly
    drive:drive:version
    drive:drive:version:readonly
    drive:drive.metadata:readonly
    drive:drive.search:readonly
    space:document:retrieve
    docs:document.comment:read
    docs:document.media:download
    docs:permission.member:retrieve
    docs:permission.member:apply
    docs:permission.setting:read
    im:message:readonly
    im:message.group_msg:get_as_user
    im:message.send_as_user
    calendar:calendar
    calendar:calendar.event:create
    calendar:calendar.event:delete
    calendar:calendar.event:join
    calendar:calendar.event:read
    calendar:calendar.event:reply
    calendar:calendar.event:transfer
    calendar:calendar.event:update
    calendar:calendar.free_busy:read
    calendar:calendar:create
    calendar:calendar:delete
    calendar:calendar:read
    calendar:calendar:readonly
    calendar:calendar:update
    calendar:room:readonly
    contact:contact.base:readonly
    contact:department.base:readonly
    contact:department.organize:readonly
    contact:job_title:readonly
    contact:user.base:readonly
    contact:user.basic_profile:readonly
    contact:user.department:readonly
    contact:user.department_path:readonly
    contact:user.dotted_line_leader_info.read
    contact:user.email:readonly
    contact:user.employee:readonly
    contact:user.employee_id:readonly
    contact:user.id:readonly
    contact:user.phone:readonly
    contact:user:search
    contact:work_city:readonly
    directory:department.base:read
    directory:department.count:read
    directory:department.department_path:read
    directory:department.has_child:read
    directory:department.leader:read
    directory:department.name:read
    directory:department.organization:read
    directory:department.parent_id:read
    directory:department:list
    directory:department:read
    directory:department:search
    directory:employee.base.avatar:read
    directory:employee.base.base:read
    directory:employee.base.department:read
    directory:employee.base.department_path:read
    directory:employee.base.description:read
    directory:employee.base.dotted_line_leaders:read
    directory:employee.base.email:read
    directory:employee.base.enterprise_email:read
    directory:employee.base.leader:read
    directory:employee.base.leader_id:read
    directory:employee.base.mobile:read
    directory:employee.base.name.another_name:read
    directory:employee.base.name.first_name:read
    directory:employee.base.name.last_name:read
    directory:employee.base.name.name:read
    directory:employee.work.base_work:read
    directory:employee.work.extension_number:read
    directory:employee.work.job_number:read
    directory:employee.work.job_title:read
    directory:employee.work.join_date:read
    directory:employee.work.positions:read
    directory:employee.work.work_country_or_region:read
    directory:employee.work.work_place:read
    directory:employee.work.work_station:read
    directory:employee:list
    directory:employee:read
    directory:employee:search
    directory:job_title.base:read
    directory:place.base:read
    im:chat.announcement:read
    im:chat.chat_pins:read
    im:chat.members:read
    im:chat.members:write_only
    im:chat.nickname:read
    im:chat.user_setting:read
    im:chat:create_by_user
    im:chat:read
    im:chat:readonly
    im:feed.flag:read
    im:feed.flag:write
    im:feed.shortcut:read
    im:feed.shortcut:write
    im:feed_group_v1:read
    im:feed_group_v1:write
    im:message.pins:read
    im:message.pins:write_only
    im:message.reactions:read
    im:message.reactions:write_only
    im:message:recall
    im:message:update
    im:resource
    minutes:minutes
    minutes:minutes.upload:write
    minutes:minutes:update
    minutes:permission:apply
    search:bot
    search:message
    vc:meeting.bot.join:write
    vc:meeting.bot.manage:write
    vc:meeting.interaction:write
    vc:meeting.message:write
    vc:recording:read
    vc:room:readonly
    offline_access
  )

  @routine_scopes ~w(
    search:message
    im:message.group_msg:get_as_user
    im:message.p2p_msg:get_as_user
    im:chat:read
    calendar:calendar.event:read
  )

  @on_demand_scopes %{
    "tables" => ~w(sheets:spreadsheet:readonly bitable:app:readonly),
    "document_writes" => ~w(
      docx:document
      docx:document:write_only
      docs:document.comment:create
      docs:document.comment:write_only
      docs:document.media:upload
    ),
    "im_read" => ~w(
      im:message:readonly
      im:message.group_msg:get_as_user
      im:message.p2p_msg:get_as_user
      im:chat:read
    ),
    "im_speak" => ~w(im:message im:message.send_as_user)
  }

  @baseline_member_on_demand_scopes @on_demand_scopes["tables"] ++
                                      @on_demand_scopes["document_writes"]

  @member_baseline_scopes Enum.uniq(
                            @routine_scopes ++
                              @baseline_user_scopes ++ @baseline_member_on_demand_scopes
                          ) -- ["offline_access"]

  @desired_default_user_scopes Enum.uniq(@baseline_user_scopes ++ ["im:message"])
  @desired_member_scopes Enum.uniq(@member_baseline_scopes ++ ["im:message"])

  # Additional active user-identity scopes declared in CFT batch-import presets
  # (e.g. mail, tasks, OKR, whiteboard, doc export, meeting id, minutes stats).
  @extended_user_scopes ~w(
    minutes:minutes.transcript:export
    minutes:minutes.statistics:read
    vc:meeting.meetingid:read
    docs:document:export
    board:whiteboard:node:read
    task:task:read
    task:tasklist:read
    task:comment:read
    task:task:write
    task:tasklist:write
    task:comment:write
    mail:user_mailbox:readonly
    mail:user_mailbox.message:readonly
    mail:user_mailbox.message.address:read
    mail:user_mailbox.message.subject:read
    mail:user_mailbox.message.body:read
    mail:user_mailbox.message:modify
    mail:user_mailbox.message:send
    okr:okr:readonly
    okr:okr
  )

  # Known app/tenant-only scopes that Feishu/Lark refuse on user OAuth
  # authorization pages (error 20027). Never silently substitute or pass them
  # into user authorization URLs.
  @tenant_only_scopes ~w(
    im:message:send
    im:message:send_as_bot
    im:message.group_at_msg:readonly
    im:message.group_at_msg.include_bot:readonly
    im:message.p2p_msg:readonly
    im:message.group_msg
    im:message.group_msg.include_bot:read
    im:message.urgent
    im:chat:create
    im:chat.members:bot_access
    application:application:self_manage
    cardkit:card:write
    tenant:tenant:readonly
    approval:approval.list:readonly
    approval:instance
    approval:task
    docx:document:create
    docs:permission.member:create
    docs:permission.member:delete
    space:document:delete
  )

  # Scopes valid for both user and tenant identities.
  @both_identity_scopes MapSet.new(~w(
    im:message
    im:message:readonly
    im:message:recall
    im:message:update
    im:message.pins:read
    im:message.pins:write_only
    im:message.reactions:read
    im:message.reactions:write_only
    im:chat:read
    im:chat:readonly
    im:chat.announcement:read
    im:chat.chat_pins:read
    im:chat.members:read
    im:chat.members:write_only
    im:resource
    search:message
    search:docs:read
    docx:document
    docx:document:readonly
    docx:document:write_only
    docs:document.comment:read
    docs:document.comment:create
    docs:document.comment:write_only
    docs:document.media:download
    docs:document.media:upload
    docs:permission.member:retrieve
    docs:permission.setting:read
    wiki:wiki
    wiki:wiki:readonly
    wiki:node:read
    wiki:node:retrieve
    wiki:space:read
    wiki:space:retrieve
    drive:drive
    drive:drive:readonly
    drive:drive:version
    drive:drive:version:readonly
    drive:drive.metadata:readonly
    drive:drive.search:readonly
    space:document:retrieve
    sheets:spreadsheet:readonly
    bitable:app:readonly
    minutes:minutes
    minutes:minutes:readonly
    minutes:minutes.basic:read
    minutes:minutes.artifacts:read
    minutes:minutes.search:read
    minutes:minutes.media:export
    minutes:permission:apply
    vc:meeting.search:read
    vc:meeting.meetingevent:read
    vc:record:readonly
    vc:note:read
    vc:meeting.bot.join:write
    vc:meeting.bot.manage:write
    vc:meeting.interaction:write
    vc:meeting.message:write
    vc:room:readonly
    calendar:calendar
    calendar:calendar.event:create
    calendar:calendar.event:delete
    calendar:calendar.event:join
    calendar:calendar.event:read
    calendar:calendar.event:reply
    calendar:calendar.event:transfer
    calendar:calendar.event:update
    calendar:calendar.free_busy:read
    calendar:calendar:create
    calendar:calendar:delete
    calendar:calendar:read
    calendar:calendar:readonly
    calendar:calendar:update
    calendar:room:readonly
    contact:contact.base:readonly
    contact:department.base:readonly
    contact:department.organize:readonly
    contact:job_title:readonly
    contact:user.base:readonly
    contact:user.basic_profile:readonly
    contact:user.department:readonly
    contact:user.department_path:readonly
    contact:user.dotted_line_leader_info.read
    contact:user.email:readonly
    contact:user.employee:readonly
    contact:user.employee_id:readonly
    contact:user.id:readonly
    contact:user.phone:readonly
    contact:work_city:readonly
    directory:department.base:read
    directory:department.count:read
    directory:department.department_path:read
    directory:department.has_child:read
    directory:department.leader:read
    directory:department.name:read
    directory:department.organization:read
    directory:department.parent_id:read
    directory:department:list
    directory:department:read
    directory:department:search
    directory:employee.base.avatar:read
    directory:employee.base.base:read
    directory:employee.base.department:read
    directory:employee.base.department_path:read
    directory:employee.base.description:read
    directory:employee.base.dotted_line_leaders:read
    directory:employee.base.email:read
    directory:employee.base.enterprise_email:read
    directory:employee.base.leader:read
    directory:employee.base.leader_id:read
    directory:employee.base.mobile:read
    directory:employee.base.name.another_name:read
    directory:employee.base.name.first_name:read
    directory:employee.base.name.last_name:read
    directory:employee.base.name.name:read
    directory:employee.work.base_work:read
    directory:employee.work.extension_number:read
    directory:employee.work.job_number:read
    directory:employee.work.job_title:read
    directory:employee.work.join_date:read
    directory:employee.work.positions:read
    directory:employee.work.work_country_or_region:read
    directory:employee.work.work_place:read
    directory:employee.work.work_station:read
    directory:employee:list
    directory:employee:read
    directory:employee:search
    directory:job_title.base:read
    directory:place.base:read
  ))

  @retired_entries [
    %{
      name: "im:message.history:readonly",
      identity: :both,
      status: :retired,
      replacement: "im:message:readonly",
      capability: :im_read
    },
    %{
      name: "im:chat.member:readonly",
      identity: :both,
      status: :retired,
      replacement: nil,
      capability: :im_read
    },
    %{
      name: "im:resource:upload",
      identity: :both,
      status: :retired,
      replacement: nil,
      capability: :im_speak
    }
  ]

  @capability_scopes %{
    "core" => ~w(offline_access),
    "docs_read" => ~w(
      docx:document:readonly
      search:docs:read
      wiki:wiki
      wiki:wiki:readonly
      wiki:node:read
      wiki:node:retrieve
      wiki:space:read
      wiki:space:retrieve
      drive:drive
      drive:drive:readonly
      drive:drive:version
      drive:drive:version:readonly
      drive:drive.metadata:readonly
      drive:drive.search:readonly
      space:document:retrieve
      docs:document.comment:read
      docs:document.media:download
      docs:permission.member:retrieve
      docs:permission.member:apply
      docs:permission.setting:read
    ),
    "docs_write" => @on_demand_scopes["document_writes"],
    "tables_read" => @on_demand_scopes["tables"],
    "meetings_read" => ~w(
      vc:meeting.search:read
      vc:meeting.meetingevent:read
      vc:record:readonly
      vc:note:read
      vc:recording:read
      vc:room:readonly
      minutes:minutes
      minutes:minutes:readonly
      minutes:minutes.basic:read
      minutes:minutes.artifacts:read
      minutes:minutes.search:read
      minutes:minutes.media:export
      minutes:permission:apply
    ),
    "calendar" => ~w(
      calendar:calendar
      calendar:calendar.event:create
      calendar:calendar.event:delete
      calendar:calendar.event:join
      calendar:calendar.event:read
      calendar:calendar.event:reply
      calendar:calendar.event:transfer
      calendar:calendar.event:update
      calendar:calendar.free_busy:read
      calendar:calendar:create
      calendar:calendar:delete
      calendar:calendar:read
      calendar:calendar:readonly
      calendar:calendar:update
      calendar:room:readonly
    ),
    "directory_read" => ~w(
      contact:contact.base:readonly
      contact:department.base:readonly
      contact:department.organize:readonly
      contact:job_title:readonly
      contact:user.base:readonly
      contact:user.basic_profile:readonly
      contact:user.department:readonly
      contact:user.department_path:readonly
      contact:user.dotted_line_leader_info.read
      contact:user.email:readonly
      contact:user.employee:readonly
      contact:user.employee_id:readonly
      contact:user.id:readonly
      contact:user.phone:readonly
      contact:user:search
      contact:work_city:readonly
      directory:department.base:read
      directory:department.count:read
      directory:department.department_path:read
      directory:department.has_child:read
      directory:department.leader:read
      directory:department.name:read
      directory:department.organization:read
      directory:department.parent_id:read
      directory:department:list
      directory:department:read
      directory:department:search
      directory:employee.base.avatar:read
      directory:employee.base.base:read
      directory:employee.base.department:read
      directory:employee.base.department_path:read
      directory:employee.base.description:read
      directory:employee.base.dotted_line_leaders:read
      directory:employee.base.email:read
      directory:employee.base.enterprise_email:read
      directory:employee.base.leader:read
      directory:employee.base.leader_id:read
      directory:employee.base.mobile:read
      directory:employee.base.name.another_name:read
      directory:employee.base.name.first_name:read
      directory:employee.base.name.last_name:read
      directory:employee.base.name.name:read
      directory:employee.work.base_work:read
      directory:employee.work.extension_number:read
      directory:employee.work.job_number:read
      directory:employee.work.job_title:read
      directory:employee.work.join_date:read
      directory:employee.work.positions:read
      directory:employee.work.work_country_or_region:read
      directory:employee.work.work_place:read
      directory:employee.work.work_station:read
      directory:employee:list
      directory:employee:read
      directory:employee:search
      directory:job_title.base:read
      directory:place.base:read
    ),
    "im_read" => @on_demand_scopes["im_read"],
    "im_speak" => @on_demand_scopes["im_speak"],
    "routine" => @routine_scopes
  }

  @scope_capability_map (for {cap_name, scopes} <- @capability_scopes,
                             scope <- scopes,
                             reduce: %{} do
                           acc -> Map.put_new(acc, scope, String.to_atom(cap_name))
                         end)

  @all_active_user_scopes Enum.uniq(
                            @desired_default_user_scopes ++
                              @desired_member_scopes ++
                              @extended_user_scopes ++
                              List.flatten(Map.values(@on_demand_scopes))
                          )

  @entries Enum.map(@all_active_user_scopes, fn name ->
             %{
               name: name,
               identity: if(MapSet.member?(@both_identity_scopes, name), do: :both, else: :user),
               status: :active,
               replacement: nil,
               capability: Map.get(@scope_capability_map, name, :extended)
             }
           end) ++
             Enum.map(@tenant_only_scopes, fn name ->
               %{
                 name: name,
                 identity: :tenant,
                 status: :active,
                 replacement: nil,
                 capability: :bot
               }
             end) ++
             @retired_entries

  @by_name Map.new(@entries, &{&1.name, &1})

  @app_only_suggestions %{
    "im:message:send" => "im_speak",
    "im:message:send_as_bot" => "im_speak",
    "im:message.group_msg" => "im_read",
    "im:message.group_msg.include_bot:read" => "im_read",
    "im:message.group_at_msg:readonly" => "im_read",
    "im:message.group_at_msg.include_bot:readonly" => "im_read",
    "im:message.p2p_msg:readonly" => "im_read"
  }

  @doc "All catalog entries."
  @spec entries() :: [entry()]
  def entries, do: @entries

  @doc "Look up a single scope entry by exact name."
  @spec lookup(String.t()) :: entry() | nil
  def lookup(name) when is_binary(name), do: Map.get(@by_name, String.trim(name))
  def lookup(_name), do: nil

  @doc "Frozen 138-scope default user sign-in baseline (excludes `im:message`)."
  @spec baseline_user_scopes() :: [String.t()]
  def baseline_user_scopes, do: @baseline_user_scopes

  @doc "Desired default user sign-in scopes (`baseline_user_scopes/0` + `im:message`)."
  @spec desired_default_user_scopes() :: [String.t()]
  def desired_default_user_scopes, do: @desired_default_user_scopes

  @doc "Frozen member device-flow baseline scopes (excludes `im:message` and `offline_access`)."
  @spec member_baseline_scopes() :: [String.t()]
  def member_baseline_scopes, do: @member_baseline_scopes

  @doc "Desired member sign-in scopes (`member_baseline_scopes/0` + `im:message`)."
  @spec desired_member_scopes() :: [String.t()]
  def desired_member_scopes, do: @desired_member_scopes

  @doc "Routine-specific user scopes."
  @spec routine_scopes() :: [String.t()]
  def routine_scopes, do: @routine_scopes

  @doc "On-demand user scope groups."
  @spec on_demand_scopes() :: %{String.t() => [String.t()]}
  def on_demand_scopes, do: @on_demand_scopes

  @doc "All active on-demand scope names."
  @spec on_demand_scope_names() :: [String.t()]
  def on_demand_scope_names,
    do: @on_demand_scopes |> Map.values() |> List.flatten() |> Enum.uniq()

  @doc "On-demand scopes that extend the baseline default sign-in (`tables` and `document_writes`)."
  @spec additive_on_demand_scope_names() :: [String.t()]
  def additive_on_demand_scope_names, do: @baseline_member_on_demand_scopes

  @doc "Supported capability names (excluding `:core`)."
  @spec capabilities() :: [String.t()]
  def capabilities,
    do:
      @capability_scopes
      |> Map.keys()
      |> Enum.reject(&(&1 == "core"))
      |> Enum.sort()

  @doc "Active user-grantable scopes for a capability name (string or atom)."
  @spec capability_scopes(String.t() | atom()) ::
          {:ok, [String.t()]} | {:error, :unknown_capability}
  def capability_scopes(name) when is_atom(name), do: capability_scopes(Atom.to_string(name))

  def capability_scopes(name) when is_binary(name) do
    case Map.fetch(@capability_scopes, String.trim(name)) do
      {:ok, scopes} -> {:ok, scopes}
      :error -> {:error, :unknown_capability}
    end
  end

  def capability_scopes(_name), do: {:error, :unknown_capability}

  @doc """
  Expand a list of capability names into their active user scopes.
  Returns `{:error, {:unknown_capabilities, unknown}}` if any name is unknown.
  """
  @spec resolve_capabilities([String.t() | atom()]) ::
          {:ok, [String.t()]} | {:error, {:unknown_capabilities, [String.t()]}}
  def resolve_capabilities(names) when is_list(names) do
    {scopes, unknown} =
      Enum.reduce(names, {[], []}, fn raw, {acc_scopes, acc_unknown} ->
        name = raw |> to_string() |> String.trim()

        cond do
          name == "" ->
            {acc_scopes, acc_unknown}

          Map.has_key?(@capability_scopes, name) ->
            {acc_scopes ++ Map.fetch!(@capability_scopes, name), acc_unknown}

          true ->
            {acc_scopes, [name | acc_unknown]}
        end
      end)

    case Enum.reverse(unknown) do
      [] -> {:ok, Enum.uniq(scopes)}
      bad -> {:error, {:unknown_capabilities, Enum.uniq(bad)}}
    end
  end

  @doc """
  Scopes that belong exclusively to `disabled_capabilities` and are NOT shared
  with any enabled controllable capability (and never `"offline_access"`).
  """
  @spec disabled_only_scopes([String.t()]) :: [String.t()]
  def disabled_only_scopes(disabled_capabilities) when is_list(disabled_capabilities) do
    all_caps = capabilities()

    disabled =
      disabled_capabilities
      |> Enum.map(&(&1 |> to_string() |> String.trim()))
      |> Enum.filter(&(&1 in all_caps))
      |> Enum.uniq()

    if disabled == [] do
      []
    else
      enabled = all_caps -- disabled

      disabled_scopes =
        disabled
        |> Enum.flat_map(&Map.get(@capability_scopes, &1, []))
        |> Enum.uniq()

      enabled_scopes =
        enabled
        |> Enum.flat_map(&Map.get(@capability_scopes, &1, []))
        |> MapSet.new()

      Enum.reject(disabled_scopes, fn scope ->
        scope == "offline_access" or MapSet.member?(enabled_scopes, scope)
      end)
    end
  end

  def disabled_only_scopes(_other), do: []

  @doc """
  Returns `{blocked_scopes, owning_disabled_capabilities}` for any scope in
  `scopes` that belongs exclusively to `disabled_capabilities`.
  """
  @spec blocked_scopes_by_disabled_capabilities([String.t()], [String.t()]) ::
          {[String.t()], [String.t()]}
  def blocked_scopes_by_disabled_capabilities(scopes, disabled_capabilities)
      when is_list(scopes) and is_list(disabled_capabilities) do
    disabled_only = MapSet.new(disabled_only_scopes(disabled_capabilities))
    blocked_scopes = Enum.filter(scopes, &MapSet.member?(disabled_only, &1))

    if blocked_scopes == [] do
      {[], []}
    else
      all_caps = capabilities()

      disabled =
        disabled_capabilities
        |> Enum.map(&(&1 |> to_string() |> String.trim()))
        |> Enum.filter(&(&1 in all_caps))
        |> Enum.uniq()
        |> Enum.sort()

      owning =
        Enum.filter(disabled, fn cap ->
          cap_scopes = Map.get(@capability_scopes, cap, [])
          Enum.any?(blocked_scopes, &(&1 in cap_scopes))
        end)

      {Enum.uniq(blocked_scopes), owning}
    end
  end

  def blocked_scopes_by_disabled_capabilities(_scopes, _disabled_capabilities), do: {[], []}

  @directory_lookup_scope "contact:user.id:readonly"

  @doc """
  Pure diagnostic over an app's enabled `user_scopes` and `tenant_scopes`
  against the organization's policy (`:disabled_capabilities`,
  `:require_directory_email_match`).

  Produces per-capability status (`"ok" | "missing" | "disabled"`),
  `directory_lookup` readiness (`contact:user.id:readonly`), and a Feishu/Lark
  developer console batch-import JSON string containing only the missing scopes
  for enabled capabilities plus missing `contact:user.id:readonly` (or `nil`
  when nothing is missing).
  """
  @spec diagnose_app_scopes(
          MapSet.t(String.t()) | [String.t()],
          MapSet.t(String.t()) | [String.t()],
          keyword()
        ) :: map()
  def diagnose_app_scopes(user_scopes, tenant_scopes, opts \\ []) do
    user_set = to_scope_set(user_scopes)
    tenant_set = to_scope_set(tenant_scopes)

    disabled_set =
      opts
      |> Keyword.get(:disabled_capabilities, [])
      |> List.wrap()
      |> Enum.map(&(&1 |> to_string() |> String.trim()))
      |> MapSet.new()

    require_dir_match? = Keyword.get(opts, :require_directory_email_match, false) == true

    cap_entries =
      Enum.map(capabilities(), fn cap ->
        required = Map.fetch!(@capability_scopes, cap)
        enabled? = not MapSet.member?(disabled_set, cap)
        missing = Enum.reject(required, &MapSet.member?(user_set, &1))
        required_count = length(required)
        granted_count = required_count - length(missing)

        status =
          cond do
            not enabled? -> "disabled"
            missing == [] -> "ok"
            true -> "missing"
          end

        %{
          id: cap,
          enabled: enabled?,
          status: status,
          granted_count: granted_count,
          required_count: required_count,
          missing_scopes: missing
        }
      end)

    dir_granted? = MapSet.member?(tenant_set, @directory_lookup_scope)

    directory_lookup = %{
      scope: @directory_lookup_scope,
      granted: dir_granted?,
      required_by_policy: require_dir_match?
    }

    missing_user =
      cap_entries
      |> Enum.filter(& &1.enabled)
      |> Enum.flat_map(& &1.missing_scopes)
      |> Enum.uniq()
      |> Enum.sort()

    missing_tenant = if dir_granted?, do: [], else: [@directory_lookup_scope]

    missing_batch_import_json =
      if missing_user == [] and missing_tenant == [] do
        nil
      else
        Jason.encode!(%{
          "scopes" => %{
            "tenant" => missing_tenant,
            "user" => missing_user
          }
        })
      end

    %{
      capabilities: cap_entries,
      directory_lookup: directory_lookup,
      missing_user_scopes: missing_user,
      missing_tenant_scopes: missing_tenant,
      all_ok: missing_user == [] and missing_tenant == [],
      missing_batch_import_json: missing_batch_import_json
    }
  end

  defp to_scope_set(%MapSet{} = set), do: set
  defp to_scope_set(list) when is_list(list), do: MapSet.new(list)
  defp to_scope_set(_other), do: MapSet.new()

  @doc "All retired scope names."
  @spec retired_scopes() :: [String.t()]
  def retired_scopes, do: Enum.map(@retired_entries, & &1.name)

  @doc "All known app/tenant-only scope names."
  @spec tenant_only_scopes() :: [String.t()]
  def tenant_only_scopes, do: @tenant_only_scopes

  @doc "True when `scope` is an active scope grantable to a user identity."
  @spec user_grantable?(String.t()) :: boolean()
  def user_grantable?(scope) when is_binary(scope) do
    case lookup(scope) do
      %{status: :active, identity: id} when id in [:user, :both] -> true
      _ -> false
    end
  end

  def user_grantable?(_scope), do: false

  @doc "True when `scope` is a known app/tenant-only scope."
  @spec tenant_only?(String.t()) :: boolean()
  def tenant_only?(scope) when is_binary(scope) do
    case lookup(scope) do
      %{identity: :tenant} -> true
      _ -> false
    end
  end

  def tenant_only?(_scope), do: false

  @doc "True when `scope` is marked `:retired` in the catalog."
  @spec retired?(String.t()) :: boolean()
  def retired?(scope) when is_binary(scope) do
    case lookup(scope) do
      %{status: :retired} -> true
      _ -> false
    end
  end

  def retired?(_scope), do: false

  @doc """
  Allowlist gate for user-identity OAuth scopes.

  Active `:user` and `:both` scopes pass through unchanged. Retired scopes with
  an active user-grantable replacement are mapped to that replacement. Known
  `:tenant`-only scopes, retired scopes without a user replacement, and unknown
  scopes are rejected with `{:error, {:invalid_user_scopes, details}}`.
  """
  @spec normalize_user_scopes([String.t()]) ::
          {:ok, [String.t()]} | {:error, {:invalid_user_scopes, map()}}
  def normalize_user_scopes(scopes) when is_list(scopes) do
    init = %{valid: [], app_only: [], retired: [], unknown: [], suggestions: []}

    acc =
      scopes
      |> Enum.map(&(&1 |> to_string() |> String.trim()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.reduce(init, fn scope, state ->
        case lookup(scope) do
          %{status: :active, identity: id} when id in [:user, :both] ->
            %{state | valid: [scope | state.valid]}

          %{status: :retired, replacement: rep} when is_binary(rep) ->
            if user_grantable?(rep),
              do: %{state | valid: [rep | state.valid]},
              else: %{state | retired: [scope | state.retired]}

          %{status: :retired} ->
            %{state | retired: [scope | state.retired]}

          %{identity: :tenant} ->
            suggestions =
              case Map.get(@app_only_suggestions, scope) do
                nil -> state.suggestions
                cap -> [cap | state.suggestions]
              end

            %{state | app_only: [scope | state.app_only], suggestions: suggestions}

          nil ->
            %{state | unknown: [scope | state.unknown]}
        end
      end)

    app_only = acc.app_only |> Enum.reverse() |> Enum.uniq()
    retired = acc.retired |> Enum.reverse() |> Enum.uniq()
    unknown = acc.unknown |> Enum.reverse() |> Enum.uniq()
    suggestions = acc.suggestions |> Enum.reverse() |> Enum.uniq()

    if app_only == [] and retired == [] and unknown == [] do
      {:ok, acc.valid |> Enum.reverse() |> Enum.uniq()}
    else
      {:error,
       {:invalid_user_scopes,
        %{
          app_only: app_only,
          retired: retired,
          unknown: unknown,
          suggestions: suggestions
        }}}
    end
  end

  @doc "Format an `:invalid_user_scopes` error detail map into an actionable message."
  @spec format_invalid_user_scopes(map()) :: String.t()
  def format_invalid_user_scopes(details) when is_map(details) do
    parts =
      []
      |> maybe_add_part(
        details[:app_only],
        fn list ->
          "app-only (tenant) scopes cannot be granted to a user identity: #{Enum.join(list, ", ")}"
        end
      )
      |> maybe_add_part(
        details[:retired],
        fn list -> "retired scopes cannot be requested: #{Enum.join(list, ", ")}" end
      )
      |> maybe_add_part(
        details[:unknown],
        fn list -> "unknown user scopes are not in the catalog: #{Enum.join(list, ", ")}" end
      )
      |> maybe_add_part(
        details[:suggestions],
        fn caps ->
          "use capabilities #{inspect(caps)} instead"
        end
      )

    Enum.join(parts, "; ")
  end

  defp maybe_add_part(parts, list, fun) when is_list(list) and list != [],
    do: parts ++ [fun.(list)]

  defp maybe_add_part(parts, _list, _fun), do: parts
end
