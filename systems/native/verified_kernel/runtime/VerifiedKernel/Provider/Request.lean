import VerifiedKernel.Provider.Messages

namespace VerifiedKernel.Provider.Request
open Data

def config (overrides apiKey authToken : Term) : KernelM Term := do
  let listValue := fun key => let v := get overrides key; if v.isList then v else nil
  let objectValue := fun key => do
    let v := get overrides key
    if !v.isMap then pure nil else do
      let pairs ← (← entries v).mapM fun (k, v) => do return (← str k, v)
      pure (.map pairs)
  let reasoning := get overrides "reasoning"
  let effort := get overrides "reasoning_effort"
  let cacheKey := get overrides "prompt_cache_key"
  let replayAfter := match get overrides "thinking_replay_after" with
    | .integer n => .integer n
    | .atom "all" => a "all"
    | .binary raw => if raw == "all".toUTF8 then a "all" else nil
    | _ => nil
  return host [("protocol", coalesce [get overrides "protocol", b ""]),
    ("model", coalesce [get overrides "model", b ""]), ("api_key", apiKey), ("auth_token", authToken),
    ("base_url", coalesce [get overrides "base_url", b ""]), ("max_tokens", get overrides "max_tokens"),
    ("prompt_caching", Term.bool (get overrides "prompt_caching" != a "false")), ("store", get overrides "store"),
    ("include", listValue "include"), ("context_management", listValue "context_management"),
    ("reasoning", if reasoning.isMap then reasoning else if nonempty effort then obj [("effort", effort)] else nil),
    ("anthropic_stream_efforts", listValue "anthropic_stream_efforts"),
    ("thinking", ← objectValue "thinking"), ("response_format", ← objectValue "response_format"),
    ("prompt_cache_key", if nonempty cacheKey then cacheKey else nil),
    ("thinking_replay_after", replayAfter),
    ("default_headers", coalesce [get overrides "default_headers", empty])]

private def text (v : Term) : String := (String.fromUTF8? (bytes v)).getD ""

private def claudeModel (model : Term) : Bool :=
  (((text model).toLower.splitOn "/").getLast?.getD "").startsWith "claude-"

/-- Path under a Vertex AI location where the Anthropic model is served. -/
private def vertexModelPath : String := "/publishers/anthropic/models/"

/-- Whether a Claude endpoint is a Vertex AI location (`…/projects/<project>/locations/<region>`),
directly or through a gateway such as Cloudflare AI Gateway's `google-vertex-ai` path. Vertex
serves the Anthropic Messages API at the model's own path. -/
def vertex (cfg : Term) : Bool :=
  match ((text (cfg.get (a "base_url"))).splitOn "/").filter (· != "") |>.reverse with
  | _ :: "locations" :: _ :: "projects" :: _ => true
  | _ => false

/-- The beta that carries `thinking.block_binding` and `input_transformations`. -/
def bindingBeta : String := "thinking-binding-controls-2026-08-01"

/-- A Claude request that carries thinking asks the API to drop a replayed
thinking block whose conversation prefix changed instead of rejecting the
request, and to report each drop in `input_transformations`. Other models on
the Anthropic protocol get no block binding, nor does Claude on Vertex AI, which rejects a beta it
does not serve. -/
def bindingControls (cfg : Term) : Bool :=
  let thinking := cfg.get (a "thinking")
  !vertex cfg && thinking.isMap && (get thinking "type" == b "adaptive" || get thinking "type" == b "enabled") &&
    claudeModel (cfg.get (a "model"))

/-- The `thinking` object of an Anthropic request. -/
def anthropicThinking (cfg : Term) : Term :=
  let thinking := cfg.get (a "thinking")
  if bindingControls cfg then
    thinking.put (b "block_binding") (obj [("prefix_mismatch_behavior", b "drop_block")])
  else thinking

private def betaHeader (header : Term) : Bool :=
  match header with
  | .tuple [name, _] => (text name).toLower == "anthropic-beta"
  | _ => false

/-- The headers with the binding beta added to the request's `anthropic-beta`
list, or as a new `anthropic-beta` header. -/
def withBindingBeta (headers : List Term) : KernelM (List Term) := do
  if !headers.any betaHeader then return headers ++ [.tuple [b "anthropic-beta", b bindingBeta]]
  headers.mapM fun header => do
    match header with
    | .tuple [name, value] =>
      if betaHeader header && !((text value).splitOn ",").any (·.trimAscii.toString == bindingBeta) then
        return .tuple [name, ← cat [value, b ",", b bindingBeta]]
      else return header
    | other => return other

/-- The five-minute cache marker. -/
def ephemeral : Term := obj [("type", b "ephemeral")]

/-- The cache marker of a request. A Claude model keeps a marked prefix for an hour: a Session's
next request often comes later than five minutes. Other models on the Anthropic protocol keep
the default marker. -/
def cacheMarker (cfg : Term) : Term :=
  if claudeModel (cfg.get (a "model")) then
    obj [("type", b "ephemeral"), ("ttl", b "1h")]
  else ephemeral

def mark (marker v : Term) : Term := if v.isMap then v.put (b "cache_control") marker else v
def markLast (marker : Term) (xs : List Term) : List Term := (xs.reverse.modifyHead (mark marker)).reverse

/-- Non-empty text blocks when `anthropicParts` split `system` into `[static, dynamic]`. -/
def systemBlocks (system : Term) : List Term :=
  match system with
  | .list xs => xs.filter nonempty
  | _ => []

def cache (system tools messages enabled trailing : Term) (marker : Term := ephemeral) : Term := Id.run do
  let parts := systemBlocks system
  if enabled == a "false" then
    let system := if parts.isEmpty then system
      else list (parts.map fun t => obj [("type", b "text"), ("text", t)])
    return .tuple [system, tools, messages]
  let mut system := system
  let mut tools := tools
  match parts with
  | first :: rest =>
    -- 1+3 split strategy: mark only the static block (block 0) so warm handovers
    -- keep the static prefix cached while preserving all 3 rolling message breakpoints.
    system := list (mark marker (obj [("type", b "text"), ("text", first)]) ::
      rest.map fun t => obj [("type", b "text"), ("text", t)])
  | [] =>
    if nonempty system then system := list [mark marker (obj [("type", b "text"), ("text", system)])]
    else if !(items tools).isEmpty then tools := list (markLast marker (items tools))
  let msgs := items messages
  let durable := Int.ofNat msgs.length - (match trailing with | .integer n => max n 0 | _ => 0)
  let mut marks := 0
  let mut distance := 0
  let mut output := []
  for (m, idx) in msgs.zipIdx |>.reverse do
    let content := get m "content"
    distance := distance + if content.isList then (items content).length else 1
    let markable := nonempty content || !(items content).isEmpty
    if marks < 3 && Int.ofNat idx < durable && markable && (marks == 0 || distance ≥ 15) then
      let blocks := if content.isBinary then [mark marker (obj [("type", b "text"), ("text", content)])]
        else markLast marker (items content)
      output := m.put (b "content") (list blocks) :: output
      marks := marks + 1
      distance := 0
    else output := m :: output
  return .tuple [system, tools, list output]

/-- The first field of an Anthropic body: the model, or on Vertex AI, which names the model in the
path, the API version. -/
def anthropicHead (cfg : Term) (vertexBody : Bool := vertex cfg) : String × Term :=
  if vertexBody then ("anthropic_version", b "vertex-2023-10-16") else ("model", cfg.get (a "model"))

theorem anthropicHead_key (cfg : Term) :
    (anthropicHead cfg).1 = "model" ∨ (anthropicHead cfg).1 = "anthropic_version" := by
  unfold anthropicHead; split <;> simp

private def anthropicEnvelope (head : String × Term) (maxTokens messages : Term) : Term :=
  obj [head, ("max_tokens", coalesce [maxTokens, i 4096]), ("messages", messages)]

def body (protocol : String) (cfg : Term) (messages tools : List Term) (mode : String) : KernelM Term := do
  let model := cfg.get (a "model")
  let toolDefs ← tools.mapM (toolSpec protocol)
  let toolDefs := if tools.isEmpty then nil else list toolDefs
  if protocol == "anthropic" then
    let .tuple [system, msgs, trailing] ← Messages.anthropicParts messages model | fail "badarg"
    let .tuple [system, specs, msgs] := cache system toolDefs msgs (cfg.get (a "prompt_caching")) trailing (cacheMarker cfg) | fail "badarg"
    let mut value := anthropicEnvelope (anthropicHead cfg) (cfg.get (a "max_tokens")) msgs
    value := putOptional (putOptional (putOptional value "system" system) "tools" specs) "thinking" (anthropicThinking cfg)
    let reasoning := cfg.get (a "reasoning")
    let effort := coalesce [get reasoning "effort", reasoning.get (a "effort")]
    let effortAllowed := member effort ["low", "medium", "high", "xhigh", "max"] &&
      (mode != "stream" || (items (cfg.get (a "anthropic_stream_efforts"))).contains effort)
    value := if effortAllowed then
      value.put (b "output_config") (obj [("effort", effort)]) else value
    return if mode == "stream" then value.put (b "stream") (a "true") else value
  if protocol == "responses" then
    let .tuple [input, instructions] ← Messages.responsesParts messages | fail "badarg"
    let mut value := putOptional (putOptional (obj [("model", model), ("input", input)]) "instructions" instructions) "tools" toolDefs
    if mode == "compact" then return value
    -- One stable key per session keeps every round of a conversation on the
    -- same provider-side prompt cache. Without it the Codex subscription proxy
    -- mints a fresh Session_id per request and the cached prefix is lost.
    for key in ["store", "include", "context_management", "reasoning", "prompt_cache_key"] do
      value := putOptional value key (cfg.get (a key))
    let format := cfg.get (a "response_format")
    if format != nil then value := value.put (b "text") (obj [("format", format)])
    value := putOptional value "max_output_tokens" (cfg.get (a "max_tokens"))
    return if mode == "stream" then value.put (b "stream") (a "true") else value
  let mut value := putOptional (obj [("model", model), ("messages", ← Messages.chat messages model)]) "tools" toolDefs
  value := putOptional value "prompt_cache_key" (cfg.get (a "prompt_cache_key"))
  value := putOptional value "response_format" (cfg.get (a "response_format"))
  let short := (((String.fromUTF8! (bytes model)).toLower.splitOn "/").getLast?.getD "").trimAscii.toString
  let cap := if ["gpt-5", "gpt-6", "o1", "o3", "o4"].any (fun s => short.startsWith s) then "max_completion_tokens" else "max_tokens"
  value := putOptional value cap (cfg.get (a "max_tokens"))
  let thinking := cfg.get (a "thinking")
  if thinking.isMap then value := value.put (b "thinking") thinking
  let reasoning := cfg.get (a "reasoning")
  if nonempty (get reasoning "effort") then value := value.put (b "reasoning_effort") (get reasoning "effort")
  let modelName := (String.fromUTF8! (bytes model)).toLower
  if modelName.startsWith "qwen" || modelName.startsWith "qwq" then
    if mode != "stream" then value := value.put (b "enable_thinking") (a "false")
    else if get thinking "type" != b "disabled" && (thinking.isMap || reasoning.isMap) then value := value.put (b "enable_thinking") (a "true")
  if mode == "stream" then
    value := value.put (b "stream") (a "true") |>.put (b "stream_options") (obj [("include_usage", a "true")])
  return value

def endpoint (protocol : String) (cfg : Term) (mode : String) : KernelM Term := do
  let base := String.ofList ((String.fromUTF8! (bytes (cfg.get (a "base_url")))).toList.reverse.dropWhile (· == '/')).reverse
  let vertexCall := protocol == "anthropic" && vertex cfg
  let path := if vertexCall then
      vertexModelPath ++ text (cfg.get (a "model")) ++ (if mode == "stream" then ":streamRawPredict" else ":rawPredict")
    else if protocol == "anthropic" then "/v1/messages" else if protocol == "responses" then
    (if mode == "compact" then "/responses/compact" else "/responses") else "/chat/completions"
  let mut headers := []
  -- No credential sends no auth header: a keyless endpoint (a local or
  -- self-hosted gateway) must not see an empty Bearer or x-api-key.
  if vertexCall then
    -- Cloudflare AI Gateway takes its own token in `cf-aig-authorization` and adds the stored
    -- Google credential; Vertex itself takes a Google access token as a bearer token.
    let key := if nonempty (cfg.get (a "auth_token")) then cfg.get (a "auth_token") else cfg.get (a "api_key")
    if nonempty key then
      let name := if (base.splitOn "://gateway.ai.cloudflare.com/").length > 1 then "cf-aig-authorization" else "authorization"
      headers := [.tuple [b name, ← cat [b "Bearer ", key]]]
  else if protocol == "anthropic" then
    if nonempty (cfg.get (a "auth_token")) then
      headers := [.tuple [b "authorization", ← cat [b "Bearer ", cfg.get (a "auth_token")]]]
    else if nonempty (cfg.get (a "api_key")) then
      headers := [.tuple [b "x-api-key", cfg.get (a "api_key")]]
    headers := headers ++ [.tuple [b "anthropic-version", b "2023-06-01"]]
  else if nonempty (cfg.get (a "api_key")) then
    headers := [.tuple [b "authorization", ← cat [b "Bearer ", cfg.get (a "api_key")]]]
  headers := headers ++ [.tuple [b "content-type", b "application/json"]]
  if protocol != "anthropic" || mode == "stream" then
    headers := headers ++ [.tuple [b "accept-encoding", b "identity"]]
  let defaults := cfg.get (a "default_headers")
  for (k, v) in (← entries defaults) do
    headers := headers ++ [.tuple [← str k, ← str v]]
  if protocol == "anthropic" && bindingControls cfg then headers ← withBindingBeta headers
  return .tuple [b (base ++ path), list headers]

/-- Assemble a Messages request from the site API's projected text turns. -/
def siteAnthropic (cfg messages system temperature topP : Term) (mode : String) : KernelM Term := do
  let .tuple [url, headers] ← endpoint "anthropic" cfg mode | fail "badarg"
  -- The site API also uses the Vertex body for a custom URL that already contains this path.
  let vertexBody := ((text url).splitOn vertexModelPath).length > 1
  let head := anthropicHead cfg vertexBody
  let mut value := putOptional (anthropicEnvelope head (cfg.get (a "max_tokens")) messages) "system" system
  -- Claude rejects sampling parameters. Other models on the Messages API accept them.
  if !claudeModel (cfg.get (a "model")) then
    if temperature != b "" then value := putOptional value "temperature" temperature
    if topP != b "" then value := putOptional value "top_p" topP
  if mode == "stream" then value := value.put (b "stream") (a "true")
  return .tuple [url, value, headers]

/-- Drop replayed Claude thinking from a message's `provider_meta`, leaving every other field
(text, tool calls, tool results, order) intact. -/
def stripThinking (m : Term) : Term :=
  let key := if m.has (a "provider_meta") then a "provider_meta" else b "provider_meta"
  let pm := m.get key
  if !pm.isMap then m
  else m.put key (removeKey (removeKey pm (a "anthropic_thinking")) (b "anthropic_thinking"))

/-- Whether `m`'s replayed Claude thinking is dropped at `boundary`. Acknowledged turns are always
dropped on Vertex AI; after a Vertex thinking-signature 400, `thinking_replay_after` drops stale
thinking up to that boundary (`id ≤ boundary`, or all messages for `"all"`), while newly generated
thinking after the boundary (`id > boundary`) is still replayed. -/
def dropThinkingAt (boundary m : Term) : Bool :=
  if field m "acknowledged" == a "true" then true
  else match boundary with
    | .atom "all" => true
    | .integer n =>
      let id := field m "id"
      id.isInteger && integerValue id ≤ n
    | _ => false

/-- An assistant message at or below the acknowledgement or thinking-replay boundary without its
replayed Claude thinking. -/
def withoutThinking (m : Term) (boundary : Term := nil) : Term :=
  if dropThinkingAt boundary m then stripThinking m else m

/-- The messages whose Claude thinking a request replays. Vertex AI binds replayed thinking to
its conversation prefix and has no `drop_block`, so a prefix that changed after acknowledgement
or mid-turn (e.g. a system prompt or prefix change across a deploy) fails requests that replay
stale thinking. There the thinking of acknowledged turns and messages at or before
`thinking_replay_after` is not replayed. New assistant turns after `thinking_replay_after` still
replay their thinking normally. -/
def thinkingReplay (protocol : String) (cfg : Term) (messages : List Term) : List Term :=
  if protocol == "anthropic" && vertex cfg then
    let boundary := cfg.get (a "thinking_replay_after")
    messages.map (withoutThinking · boundary)
  else messages

/-- Whether `m` carries non-empty replayed Claude thinking for `model` after `thinkingReplay`. -/
def hasReplayedThinking (m model : Term) : Bool :=
  if Messages.openaiRole m != b "assistant" then false
  else
    let text := coalesce [field m "content", b ""]
    let hasText := !missing text
    let hasCalls := !(items (field m "tool_calls")).isEmpty
    if !hasText && !hasCalls then false
    else
      let metadata := field m "provider_meta"
      let recorded := coalesce [get metadata "anthropic_thinking_model", metadata.get (a "anthropic_thinking_model")]
      if recorded.isBinary && model.isBinary && recorded != model then false
      else !(Messages.thinking (wrap (coalesce [get metadata "anthropic_thinking", metadata.get (a "anthropic_thinking")]))).isEmpty

/-- The thinking replay boundary invalidated when Vertex AI rejects replayed thinking signatures:
`nil` if this request is not Vertex AI Anthropic or replayed no thinking blocks; `.integer maxId`
when every replayed thinking message carries an integer `id`; or `.atom "all"` otherwise. -/
def invalidatedThinkingBoundary (protocol : String) (cfg : Term) (messages : List Term) : Term :=
  if protocol != "anthropic" || !vertex cfg then nil
  else
    let model := cfg.get (a "model")
    let replayed := (thinkingReplay protocol cfg
      (Messages.settledTurns false (Messages.replyOrder messages))).filter (hasReplayedThinking · model)
    if replayed.isEmpty then nil
    else
      let ids := replayed.map (field · "id")
      if ids.all Term.isInteger then
        .integer (ids.foldl (fun acc id => max acc (integerValue id)) 0)
      else a "all"

private def isThinkingBlock (block : Term) : Bool :=
  block.isMap && member (get block "type") ["thinking", "redacted_thinking"]

/-- Strip replayed `thinking` and `redacted_thinking` blocks from an already-encoded Vertex AI
Anthropic JSON body. Returns `nil` if `cfg` is not Vertex AI, no assistant thinking block was
present, or stripping would leave an assistant message with empty content. Preserves `system`,
`tools`, `cache_control`, text, tool calls/results, and message order. -/
def stripEncodedAnthropicThinking (cfg body : Term) : KernelM Term := do
  if !vertex cfg then return nil
  let some decoded := decode body | return nil
  if !decoded.isMap then return nil
  let msgsTerm := get decoded "messages"
  if !msgsTerm.isList then return nil
  let mut removed := false
  let mut out := []
  for m in items msgsTerm do
    if m.isMap && get m "role" == b "assistant" && (get m "content").isList then
      let blocks := items (get m "content")
      let kept := blocks.filter (fun blk => !isThinkingBlock blk)
      if kept.length < blocks.length then
        if kept.isEmpty then return nil
        removed := true
        out := m.put (b "content") (list kept) :: out
      else
        out := m :: out
    else
      out := m :: out
  if !removed then return nil
  encode (decoded.put (b "messages") (list out.reverse))

def encodedBody (protocol : String) (cfg : Term) (messages tools : List Term) (mode : String) : KernelM Term := do
  let messages := (thinkingReplay protocol cfg
    (Messages.settledTurns (protocol == "responses") (Messages.replyOrder messages))).map Messages.boundedCallIds
  let messages := if protocol == "anthropic" then messages else messages.map scrub
  let tools := if protocol == "anthropic" then tools else tools.map scrub
  encode (scrub (← body protocol cfg messages tools mode))

end VerifiedKernel.Provider.Request
