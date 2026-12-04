import VerifiedKernel.Data

namespace VerifiedKernel.Session.ProviderReplies
open Data

structure RouteParam where
  name : String
  contextKey : String
  fallbackKey : Option String := none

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
     params := [⟨"channel", "channel_id", none⟩, ⟨"thread_ts", "thread_ts", some "message_ts"⟩]
     excludeOnboarding := true },
   { provider := "feishu"
     operations := ["reply_text", "reply_file"]
     params := [⟨"message_id", "message_id", none⟩] },
   { provider := "lark"
     operations := ["send_message"]
     params := [⟨"chat_id", "chat_id", none⟩, ⟨"reply_to", "message_id", none⟩] },
   { provider := "imessage"
     operations := ["send_message", "send_image", "send_file"]
     params := [⟨"chat_id", "chat_id", none⟩] },
   { provider := "wechat"
     operations := ["reply_text", "reply_image", "reply_file"] },
   { provider := "signal"
     operations := ["send_message"]
     params := [⟨"chat_id", "chat_id", none⟩] },
   { provider := "wecom"
     operations := ["send_message"]
     params := [⟨"chat_id", "chat_id", none⟩] }]

def routeFor (provider : Term) : Option Route :=
  routes.find? (fun route => provider == b route.provider)

def failureProvider (provider : Term) : Bool :=
  provider == b "telegram" || provider == b "internal" || (routeFor provider).isSome

end VerifiedKernel.Session.ProviderReplies
