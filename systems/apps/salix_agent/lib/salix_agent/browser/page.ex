defmodule SalixAgent.Browser.Page do
  @moduledoc """
  The page-side helper script and the expressions that call it.

  `priv/browser/page.js` runs in the tab's isolated world, so website scripts
  cannot see it. It keeps the ref table (`e12` -> element) of the current
  document, builds text snapshots, resolves targets and prepares form fields.
  """

  @script_path Path.expand("../../../priv/browser/page.js", __DIR__)
  @external_resource @script_path
  @script File.read!(@script_path)

  @doc "The expression that installs the helpers and then evaluates `call`."
  def expression(call), do: @script <> "\n" <> call

  def snapshot_call(opts), do: "__salix.snapshot(#{Jason.encode!(opts)})"

  def resolve_click_call(target, opts),
    do: "__salix.resolveClick(#{Jason.encode!(target)}, #{Jason.encode!(opts)}, false)"

  def resolve_fill_call(target, opts, text),
    do:
      "__salix.resolveFill(#{Jason.encode!(target)}, #{Jason.encode!(opts)}, #{Jason.encode!(text)})"

  def resolve_select_call(target, opts, value),
    do:
      "__salix.resolveSelect(#{Jason.encode!(target)}, #{Jason.encode!(opts)}, #{Jason.encode!(value)})"

  def resolve_focus_call(target, opts),
    do: "__salix.resolveFocus(#{Jason.encode!(target)}, #{Jason.encode!(opts)})"

  def resolve_scroll_to_call(target, opts),
    do: "__salix.resolveScrollTo(#{Jason.encode!(target)}, #{Jason.encode!(opts)})"

  def check_call(condition), do: "__salix.check(#{Jason.encode!(condition)})"
  def scroll_by_call(x, y), do: "__salix.scrollBy(#{Jason.encode!(x)}, #{Jason.encode!(y)})"
  def extract_call(opts), do: "__salix.extract(#{Jason.encode!(opts)})"

  def snapshot(opts), do: expression(snapshot_call(opts))

  def resolve(target, opts),
    do: expression("__salix.resolve(#{Jason.encode!(target)}, #{Jason.encode!(opts)})")

  def element(ref), do: expression("__salix.element(#{Jason.encode!(ref)})")

  def check(condition), do: expression(check_call(condition))

  def scroll_by(x, y), do: expression(scroll_by_call(x, y))

  @doc "A function declaration for `Runtime.callFunctionOn` on an element."
  def method(name, args \\ []) do
    arguments = Enum.map_join(["this" | Enum.map(args, &Jason.encode!/1)], ", ", & &1)
    "function() { return __salix.#{name}(#{arguments}); }"
  end
end
