defmodule BridgeForTeams.LarkScopes do
  @moduledoc """
  The permission scopes a Lark app needs for its bot.

  The Swarm Connections page and `bft lark scopes` show them as one JSON for
  the batch import of the Lark Developer Console (Permissions & Scopes). The
  bot's scopes are for the app's own identity (`tenant`). The `user` scopes
  are what a person grants when they sign in so the bot can work as them:
  meetings, notes, recordings, documents, group chats, the directory and
  calendars
  (`SalixStore.OAuth.Adapters.Lark`).
  They include every user scope a Team Workspace member's own sign-in with
  the organization's app asks for (`SalixStore.OAuth.LarkDevice.member_scopes/1`).

  Keep the names equal to the scope catalog of the Lark open platform
  (`open.larksuite.com`). A scope takes effect with the next published
  version of the app.

  The import names the same scopes as the Feishu one
  (`BridgeForTeams.FeishuScopes`): approval processing as the bot, and the
  user-identity search, Minutes, calendar, documents, Base, whiteboard, tasks,
  mail and OKR permissions a person may grant. A scope here does not install
  its tool.

  `im:message.group_msg` lets Lark deliver every message of a group. Without
  it only a message that mentions the bot arrives, so a thread cannot go on
  without a mention and only mentions are recorded.
  """

  # Messages, files, chats, and the directory reads of `lark.get_user`,
  # `lark.list_contact_scopes` and the department operations. The bot joins a
  # Lark video meeting it is invited to and reads what is said there
  # (`SalixIM.Provider.Lark.MeetingBot`).
  @messaging_scopes ~w(
    im:message
    im:message:send_as_bot
    im:message.p2p_msg:readonly
    im:message.group_at_msg:readonly
    im:message.group_msg
    im:message.reactions:read
    im:resource
    im:chat:readonly
    contact:contact.base:readonly
    contact:user.base:readonly
    contact:department.base:readonly
    contact:user.email:readonly
    contact:user.department:readonly
    vc:meeting.bot.join:write
  )

  # Cloud documents and Minutes, read and edited as the bot
  # (`SalixIM.Provider.Lark.Docs`, `SalixIM.Provider.Lark.Minutes`). Lark
  # lists wiki spaces and nodes with the two `retrieve` scopes.
  @document_scopes BridgeForTeams.LarkSuiteScopes.documents() ++
                     ~w(
                     vc:meeting.meetingevent:read
                     vc:note:read
                     vc:record:readonly
                   )

  # Approval processing as the bot, as on Feishu.
  @approval_scopes ~w(
    approval:approval.list:readonly
    approval:instance
    approval:task
  )

  # User-identity permissions the import declares besides those of a sign-in,
  # as on Feishu: search, Minutes, calendars, documents, Base, whiteboards,
  # tasks, mail and OKR.
  @declared_user_scopes BridgeForTeams.LarkSuiteScopes.user()

  # The rest of the daily work as the bot: group messages and chats,
  # the directory and organization, search, Minutes, calendars and meeting
  # rooms, and video meetings. Taken from the official larksuite/cli and
  # checked against the platform's scope catalog for the app identity; no
  # administration (roles, resignations, group moderation).
  @work_scopes BridgeForTeams.LarkSuiteScopes.work() ++
                 ~w(
                 im:chat.members:read
                 im:chat.members:write_only
                 im:chat:create
                 im:chat:read
                 im:message.group_at_msg.include_bot:readonly
                 im:message.group_msg.include_bot:read
                 im:message.pins:read
                 im:message.pins:write_only
                 im:message.reactions:write_only
                 im:message.urgent
                 im:message:readonly
                 im:message:recall
                 im:message:update
                 minutes:minutes
                 search:message
                 vc:meeting.bot.manage:write
                 vc:meeting.interaction:write
                 vc:meeting.message:write
                 vc:room:readonly
               )

  # Whether the app is available to a person who asks for a station tool
  # (`SalixIM.Provider.Lark.AppAvailability`), as on Feishu.
  @station_scopes ~w(
    application:application:self_manage
  )

  @doc "The presets to show. Lark has one."
  @spec import_cards() :: [map()]
  def import_cards do
    [
      %{
        id: "bot",
        title: "Lark bot",
        description:
          "App-identity permissions for messaging, directory access, meetings, approval processing, documents, and Minutes, and the user permissions of a Lark account sign-in.",
        json: import_json(),
        required_scopes: required_scope_ids()
      }
    ]
  end

  alias SalixStore.OAuth.LarkSuite.ScopeCatalog

  @doc "The batch-import JSON of the Lark Developer Console."
  @spec import_json() :: String.t()
  def import_json, do: Jason.encode!(import_payload(), pretty: true)

  @spec import_payload() :: map()
  def import_payload,
    do: %{
      "scopes" => %{
        "tenant" => required_scope_ids(),
        "user" =>
          Enum.uniq(
            @declared_user_scopes ++
              ScopeCatalog.desired_default_user_scopes() ++
              on_demand_user_scopes() ++
              ScopeCatalog.desired_member_scopes()
          )
      }
    }

  @spec required_scope_ids() :: [String.t()]
  def required_scope_ids,
    do:
      @messaging_scopes ++ @approval_scopes ++ @document_scopes ++ @work_scopes ++ @station_scopes

  @doc "The scopes a person grants when they sign in for the bot."
  @spec user_scope_ids() :: [String.t()]
  def user_scope_ids, do: SalixStore.OAuth.Adapters.Lark.default_scopes()

  @doc """
  The user scopes a person grants only when a need asks for them (table
  reads, document edits). The import offers them, so a sign-in that asks for
  them is not refused.
  """
  @spec on_demand_user_scopes() :: [String.t()]
  def on_demand_user_scopes,
    do: ScopeCatalog.on_demand_scope_names() -- ScopeCatalog.baseline_user_scopes()

  @spec document_scope_ids() :: [String.t()]
  def document_scope_ids, do: @document_scopes
end
