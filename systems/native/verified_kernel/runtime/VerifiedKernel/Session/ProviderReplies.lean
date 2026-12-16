import VerifiedKernel.Data

namespace VerifiedKernel.Session.ProviderReplies
open Data

structure RouteParam where
  name : String
  contextKey : String
  fallbackKey : Option String := none
  optionalOnSend : Bool := false

structure Route where
  provider : String
  operations : List String
  params : List RouteParam := []
  excludeOnboarding : Bool := false

/-- The kernel's external source reply routes. The route supplies operation
names and reads destination parameters from the accepted ingress origin. -/
private def routes : List Route :=
  [{ provider := "slack"
     operations := ["reply_message"]
     params := [⟨"channel", "channel_id", none, false⟩, ⟨"thread_ts", "thread_ts", some "message_ts", false⟩]
     excludeOnboarding := true },
   { provider := "feishu"
     operations := ["reply_text", "reply_file"]
     params := [⟨"message_id", "message_id", none, false⟩] },
   { provider := "lark"
     operations := ["send_message"]
     params := [⟨"chat_id", "chat_id", none, false⟩, ⟨"reply_to", "message_id", none, false⟩] },
   { provider := "imessage"
     operations := ["send_message", "send_image", "send_file"]
     params := [⟨"chat_id", "chat_id", none, false⟩] },
   { provider := "wechat"
     operations := ["reply_text", "reply_image", "reply_file", "reply_video"] },
   { provider := "signal"
     operations := ["send_message"]
     params := [⟨"chat_id", "chat_id", none, true⟩] },
   { provider := "qq"
     operations := ["send_message"]
     params := [⟨"chat_id", "chat_id", none, true⟩] },
   { provider := "line"
     operations := ["send_message"]
     params := [⟨"chat_id", "chat_id", none, true⟩] },
   { provider := "wecom"
     operations := ["send_message"]
     params := [⟨"chat_id", "chat_id", none, true⟩] }]

def routeFor (provider : Term) : Option Route :=
  routes.find? (fun route => provider == b route.provider)

/-- Route parameter names that may be omitted when sending through `tool`
because the provider defaults them to the current chat. -/
def optionalParamsForTool (tool : Term) : List String :=
  match tool with
  | .binary raw =>
    match (String.fromUTF8? raw).map (fun name => name.splitOn ".") with
    | some ["im_api", provider, op] =>
      match routes.find? (fun route => route.provider == provider && route.operations.contains op) with
      | some route => (route.params.filter (·.optionalOnSend)).map (·.name)
      | none => []
    | _ => []
  | _ => []

def failureProvider (provider : Term) : Bool :=
  provider == b "telegram" || provider == b "internal" || (routeFor provider).isSome

end VerifiedKernel.Session.ProviderReplies
