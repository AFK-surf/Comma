import VerifiedKernel.Json

namespace VerifiedKernel.Provider
open Data

def obj (fields : List (String × Term)) : Term := .map (fields.map fun (k, v) => (b k, v))
def host (fields : List (String × Term)) : Term := .map (fields.map fun (k, v) => (a k, v))
@[inline] def get (m : Term) (key : String) : Term := m.get (b key)
@[inline] def field (m : Term) (key : String) : Term :=
  let v := m.get (a key)
  if v.truthy then v else get m key
def coalesce (xs : List Term) : Term := (xs.find? Term.truthy).getD nil
def items : Term → List Term | .list xs => xs | _ => []
def bytes : Term → ByteArray | .binary raw => raw | _ => ByteArray.empty
def nonempty (v : Term) : Bool := v.isBinary && v != b ""
def str (v : Term) : KernelM Term := stringChars v
def cat (xs : List Term) : KernelM Term := do
  return .binary ((← xs.mapM str).foldl (fun acc v => acc ++ bytes v) ByteArray.empty)
def join (xs : List Term) (sep : String := "") : KernelM Term := do
  -- Do not materialize interspersed cells: Lean's intersperseTR retains a
  -- native frame per fragment on the bounded dirty-scheduler stack.
  let mut output := ByteArray.empty
  let mut first := true
  for value in xs do
    if !first then output := output ++ sep.toUTF8
    output := output ++ bytes (← str value)
    first := false
  return .binary output
def encode (v : Term) : KernelM Term := do
  let some raw ← Json.encode v | fail "badarg"
  return .binary raw
def decode (v : Term) : Option Term := if v.isBinary then Json.decode (bytes v) else none
def putOptional (m : Term) (k : String) (v : Term) : Term :=
  if v == nil then m else m.put (b k) v
def trimmed (v : Term) : KernelM Term := return .binary (trim (bytes (← str v)))
def member (v : Term) (values : List String) : Bool := values.any (v == b ·)
def mergeMaps (x y : Term) : Term :=
  match y with | .map entries => entries.foldl (fun acc (k, v) => acc.put k v) x | _ => x
def removeKey (m : Term) (key : Term) : Term :=
  match m with | .map entries => .map (entries.filter (·.1 != key)) | _ => m

private def scrubBytesInvalid (raw : ByteArray) : ByteArray := Id.run do
  let mut output := ByteArray.emptyWithCapacity raw.size
  let mut pos := 0
  for _ in [:raw.size] do
    if pos ≥ raw.size then break
    let mut width := 0
    for n in [1:5] do
      if pos + n ≤ raw.size && (raw.extract pos (pos + n)).validateUTF8 then
        width := n
        break
    if width == 0 then
      output := output ++ "�".toUTF8
      pos := pos + 1
    else
      output := raw.copySlice pos output output.size width false
      pos := pos + width
  return output

def scrubBytes (raw : ByteArray) : ByteArray :=
  if raw.validateUTF8 then raw else scrubBytesInvalid raw

def scrubFuel : Nat → Term → Term
  | 0, value => value
  | _ + 1, .binary raw => .binary (scrubBytes raw)
  | fuel + 1, .list xs => list (xs.map (scrubFuel fuel))
  | fuel + 1, .map xs =>
    if xs.any (·.1 == a "__struct__") then .map xs
    else .map (xs.map (fun pair => (scrubFuel fuel pair.1, scrubFuel fuel pair.2)))
  | _, value => value

private def isCleanFuel : Nat → Term → Bool
  | 0, _ => true
  | _ + 1, .binary raw => raw.validateUTF8
  | fuel + 1, .list xs => xs.all (isCleanFuel fuel)
  | fuel + 1, .map xs =>
    if xs.any (·.1 == a "__struct__") then true
    else xs.all (fun pair => isCleanFuel fuel pair.1 && isCleanFuel fuel pair.2)
  | _, _ => true

private def isCleanDeferred : Nat → Term → Stackless Bool
  | 0, _ => .done true
  | fuel + 1, value => .delay fun _ =>
    match value with
    | .binary raw => .done raw.validateUTF8
    | .list xs => Stackless.allM (isCleanDeferred fuel) xs
    | .map xs =>
      if xs.any (·.1 == a "__struct__") then .done true
      else Stackless.allM (fun pair =>
        Stackless.both (isCleanDeferred fuel pair.1) fun _ => isCleanDeferred fuel pair.2) xs
    | _ => .done true

private theorem isCleanDeferred_eq (fuel : Nat) (value : Term) :
    (isCleanDeferred fuel value).run = isCleanFuel fuel value := by
  induction fuel generalizing value with
  | zero => rfl
  | succ fuel ih =>
    cases value <;>
      simp only [isCleanDeferred, isCleanFuel, Stackless.run, Stackless.run_delay, Stackless.run_allM, ih]
    split <;> simp [Stackless.run, ih]

private theorem scrubFuel_eq_of_isClean (fuel : Nat) (value : Term)
    (h : isCleanFuel fuel value = true) : scrubFuel fuel value = value := by
  induction fuel generalizing value with
  | zero => rfl
  | succ fuel ih =>
    cases value with
    | binary raw =>
      simp only [isCleanFuel] at h
      simp [scrubFuel, scrubBytes, h]
    | list xs =>
      simp only [isCleanFuel, List.all_eq_true] at h
      simp only [scrubFuel, list, Term.list.injEq]
      induction xs with
      | nil => rfl
      | cons x xs ihxs =>
        simp only [List.map_cons]
        rw [ih x (h x (by simp)), ihxs (fun y hy => h y (by simp [hy]))]
    | map xs =>
      simp only [isCleanFuel] at h
      simp only [scrubFuel]
      by_cases hs : xs.any (·.1 == a "__struct__") = true
      · simp [hs]
      · rw [if_neg hs] at h ⊢
        clear hs
        simp only [List.all_eq_true, Bool.and_eq_true] at h
        congr 1
        induction xs with
        | nil => rfl
        | cons p ps ihps =>
          cases p with
          | mk k v =>
            simp only [List.map_cons]
            have hp := h (k, v) (by simp)
            rw [ih k hp.1, ih v hp.2, ihps (fun q hq => h q (by simp [hq]))]
    | _ => rfl

private def scrubDeferred : Nat → Term → Stackless Term
  | 0, value => .done value
  | fuel + 1, value => .delay fun _ => do
    match value with
    | .binary raw => return .binary (scrubBytes raw)
    | .list xs => return list (← Stackless.mapM (scrubDeferred fuel) xs)
    | .map xs =>
      if xs.any (·.1 == a "__struct__") then return .map xs
      return .map (← Stackless.mapM (fun pair => do
        return (← scrubDeferred fuel pair.1, ← scrubDeferred fuel pair.2)) xs)
    | _ => return value

private theorem scrubDeferred_eq (fuel : Nat) (value : Term) :
    (scrubDeferred fuel value).run = scrubFuel fuel value := by
  induction fuel generalizing value with
  | zero => rfl
  | succ fuel ih =>
    cases value <;> simp [scrubDeferred, scrubFuel, ih]
    split <;> simp [ih]

def scrubFuelImpl (fuel : Nat) (value : Term) : Term :=
  if (isCleanDeferred fuel value).run then value
  else (scrubDeferred fuel value).run

@[csimp] theorem scrubFuel_eq_scrubFuelImpl : @scrubFuel = @scrubFuelImpl := by
  funext fuel value
  unfold scrubFuelImpl
  split
  · rename_i h
    rw [isCleanDeferred_eq] at h
    exact scrubFuel_eq_of_isClean fuel value h
  · exact (scrubDeferred_eq fuel value).symm

def scrub (value : Term) : Term := scrubFuel (value.depth + 1) value

def toolName (name : Term) : Bool :=
  let raw := bytes name
  let alpha := fun c : UInt8 => (c ≥ 65 && c ≤ 90) || (c ≥ 97 && c ≤ 122)
  name.isBinary && raw.size > 0 && raw.size ≤ 64 && alpha raw[0]! &&
    raw.data.all (fun c => alpha c || (c ≥ 48 && c ≤ 57) || c == 95 || c == 45)

def toolSpec (protocol : String) (spec : Term) : KernelM Term := do
  let name := get spec "name"
  if !toolName name then fail "badarg" [b "invalid provider tool name"]
  let schema := get spec "input_schema"
  if !schema.isMap then fail "badarg" [b "tool spec is missing input_schema"]
  let description := get spec "description"
  if protocol == "anthropic" then
    return obj [("name", name), ("description", description), ("input_schema", schema)]
  if protocol == "responses" then
    return obj [("type", b "function"), ("name", name), ("description", description), ("parameters", schema)]
  let f := obj [("name", name), ("parameters", schema)]
  let f := if description.isBinary && !missing description then f.put (b "description") description else f
  return obj [("type", b "function"), ("function", f)]

def result (text : Term) (calls : List Term) (metadata : Term := empty) (assistant := false) : Term :=
  if !calls.isEmpty || assistant then
    .tuple ([a "assistant", text, list calls] ++ if metadata == empty then [] else [metadata])
  else if metadata == empty then .tuple [a "final", text]
  else .tuple [a "final", text, metadata, empty]

def attachTrace (result extra : Term) : Term :=
  if !extra.isMap || extra == empty then result else
  let merge (m : Term) := mergeMaps (if m.isMap then m else empty) extra
  match result with
  | .tuple [.atom "final", text] => .tuple [a "final", text, extra]
  | .tuple [.atom "final", text, traceMeta] => .tuple [a "final", text, merge traceMeta]
  | .tuple [.atom "final", text, providerMeta, traceMeta] => .tuple [a "final", text, providerMeta, merge traceMeta]
  | .tuple [.atom "assistant", text, calls] => .tuple [a "assistant", text, calls, nil, extra]
  | .tuple [.atom "assistant", text, calls, providerMeta] => .tuple [a "assistant", text, calls, providerMeta, extra]
  | .tuple [.atom "assistant", text, calls, providerMeta, traceMeta] => .tuple [a "assistant", text, calls, providerMeta, merge traceMeta]
  | _ => result

end VerifiedKernel.Provider
