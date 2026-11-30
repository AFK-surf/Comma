defmodule SalixIM.TaskRequesterRefs do
  @moduledoc """
  The Task conversation `source_refs` keys that say whose Task it is.

  `ifc_requester` is the person whose Task it is, encoded
  (`SalixAgent.Principal`), whom its sandbox's station acts for; the key keeps
  its stored name. `origin_chat` is the chat the Task was asked for in
  (provider, connect, scope and chat type, or the internal Conversation),
  which cross-Group search reads. Both are written once, server-side, by the
  operation that creates the Task. Declaring them protected keeps the generic
  conversation API, and therefore any agent, from introducing, changing or
  removing them.
  """

  def protected_source_ref_keys, do: ["ifc_requester", "origin_chat"]
end
