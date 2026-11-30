defmodule SalixIM.Triage.ResearchTools do
  @moduledoc """
  The calls a Triage Task's Worker may make for research
  (`SalixIM.Triage.InvestigationAuthority`): reads, calls that carry no
  content anywhere, and writes that stay private to the Agent. Nothing that
  sends content out of Salix, to a person, or into the Group's shared state.

  The Worker's own tool disclosure still decides which tools it has.
  """

  # Metadata provider operations that carry no content.
  @contentless MapSet.new(~w(
    slack.add_reaction slack.pin_message slack.unpin_message slack.delete_message
    slack.join_channel slack.leave_thread slack.create_channel slack.invite_users slack.list_emoji
    slack.set_canvas_access slack.delete_canvas_access slack.delete_canvas
    feishu.add_reaction feishu.remove_reaction feishu.pin_message
    feishu.unpin_message feishu.delete_message
    feishu.resolve_doc_comment feishu.remove_doc_member feishu.delete_doc
    feishu.request_minute_access feishu.join_chat
    signal.react signal.delete_message signal.join_group signal.add_members
    signal.remove_members signal.leave_group
    qq.delete_message
    lark.add_reaction lark.remove_reaction lark.pin_message lark.unpin_message
    lark.delete_message
    lark.resolve_doc_comment lark.remove_doc_member lark.delete_doc
    lark.request_minute_access lark.join_chat
  ))

  @read_prefixes ~w(
    slack.get_ slack.list_ slack.search slack.message_search slack.semantic_search
    slack.fetch_ feishu.get_ feishu.list_ feishu.search_ feishu.fetch_ feishu.lookup_ feishu.read_
    internal.read_ internal.search_ internal.list_ internal.get_
    telegram.get_ wechat.get_ signal.list_ qq.list_ qq.search_ qq.fetch_ qq.get_ line.list_
    lark.get_ lark.list_ lark.search_ lark.fetch_ lark.lookup_ lark.read_
  )

  @document_reshape ~w(block_delete block_move_after block_copy_insert_after)

  @fs_reads ~w(fs.read_file fs.list_files fs.grep fs.glob fs.stat_file)

  @reads ~w(
    memory.get memory.search memory.ask_worker group.search_conversations group.read_conversation
    mcp.list history.list history.search history.get tool_call.get_result tool_call.get_status
    meeting.read_summary_materials meeting.preparation.read_shared_source
    meeting.preparation.read_recipient meeting.preparation.read_status
    loop.sdk loop.list loop.get station.list station.fs device.screens device.list device.get
    tailnet.status tailnet.peers device.lan_discover
  )

  @contentless_tools ~w(
    help wait_for end_turn agent.list im.connects_list im.provider_apis_list
    loop.pause loop.resume loop.delete loop.webhook loop.subscribe cloud_vm.start
    device.secret_delete tailnet.disconnect
    daily_brief.set_time daily_brief.set_channel daily_brief.set_project daily_brief.set_github
  )

  @contentless_prefixes ~w(recommendations. plugin. skill. oauth. runtime. location. peers. calendar.)

  @agent_private ~w(migration.resolve migration.finish loop.create loop.send ui.create)

  @doc "True when `name` with `args` reads, carries no content, or writes only privately."
  @spec permitted?(String.t(), map()) :: boolean()
  def permitted?("im_api." <> operation, args), do: provider_operation?(operation, args)
  def permitted?("js.run", _args), do: false
  def permitted?(name, _args) when name in @reads or name in @contentless_tools, do: true
  def permitted?(name, _args) when name in @agent_private, do: true

  def permitted?("loop.build", args), do: not drive?(arg(args, "path"))

  def permitted?("fs." <> _ = name, args) do
    cond do
      name in @fs_reads or String.starts_with?(name, "fs.read") or
          String.starts_with?(name, "fs.list") ->
        true

      name == "fs.delete_file" ->
        true

      name in ~w(fs.copy_file fs.move_file) ->
        not drive?(arg(args, "to"))

      true ->
        not drive?(arg(args, "path"))
    end
  end

  def permitted?("station.process", args), do: arg(args, "action") == "stop"
  def permitted?("station.session", args), do: arg(args, "action") == "status"

  def permitted?(name, args) when name in ~w(env.process_list env.process_tail),
    do: SalixAgent.Stations.station_id(arg(args, "device_id")) != nil

  def permitted?(name, _args)
      when name in ~w(meeting.submit_summary meeting.preparation.publish_report
                      meeting.preparation.record_decision meeting.preparation.publish_personal_report),
      do: false

  def permitted?(name, _args) when is_binary(name) do
    String.starts_with?(name, "meeting.") or
      Enum.any?(@contentless_prefixes, &String.starts_with?(name, &1))
  end

  def permitted?(_name, _args), do: false

  defp provider_operation?(operation, args) do
    api = String.replace(operation, "/", ".")

    cond do
      MapSet.member?(@contentless, api) ->
        true

      Enum.any?(@read_prefixes, &String.starts_with?(api, &1)) ->
        true

      api in ~w(internal.triage.read_source internal.triage.read_memory internal.triage.read_context
                internal.station_task.list internal.task.list internal.usage.query internal.label.list) ->
        true

      api in ~w(feishu.update_doc lark.update_doc) ->
        arg(args, "command") in @document_reshape

      api in ~w(feishu.update_doc_link_share lark.update_doc_link_share) ->
        not String.starts_with?(arg(args, "link_share_entity"), "tenant")

      # A new document shared with a chat or a person sends its content out.
      api in ~w(feishu.create_doc lark.create_doc) ->
        arg(args, "parent") == "" and arg(args, "share_chat_id") == "" and
          arg(args, "share_user_id") == ""


      true ->
        false
    end
  end

  defp drive?(path), do: path != "" and SalixAgent.DriveMount.matches?(path)

  defp arg(args, key) when is_map(args) do
    case Map.get(args, key) do
      value when is_binary(value) -> String.trim(value)
      nil -> ""
      value -> value |> to_string() |> String.trim()
    end
  end

  defp arg(_args, _key), do: ""
end
