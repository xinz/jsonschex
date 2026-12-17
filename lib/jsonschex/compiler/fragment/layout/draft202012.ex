defmodule JSONSchex.Compiler.Fragment.Layout.Draft202012 do
  @moduledoc false

  alias JSONSchex.Compiler.Fragment.ReferenceRewrite
  alias JSONSchex.Draft202012.ScopeScanner
  alias JSONSchex.URIUtil

  # Draft 2020-12 evaluates $ref siblings, so the entry can share the root
  # with generated definitions without moving any pointer targets.
  def defs_key(), do: "$defs"

  def effective_entry(entry), do: entry
  def definitions_owner(%{"$defs" => _} = entry, _resource), do: entry
  def definitions_owner(_entry, resource), do: resource
  def plan(_document, _base, _context, _entry, _external, _reached), do: {%{}, []}

  def build_root(_document, entry, %{path_in_resource: []} = context, rewrite) do
    ReferenceRewrite.resource(entry, context.inherited_base, rewrite, :schema)
  end

  def build_root(_document, entry, context, %{redirects: redirects}) when map_size(redirects) == 0 do
    Map.merge(context.resource, entry)
  end

  def build_root(document, entry, context, rewrite) do
    # Pointers start at the resource root, not at the nested entry. OpenAPI
    # slots in the document can be ordinary extensions in the entry schema.
    entry = ReferenceRewrite.rewrite(entry, context.inherited_base, rewrite, :schema)
    role = if context.resource === document, do: :document, else: :schema

    context.resource
    |> ReferenceRewrite.resource_object(context.resource_base, rewrite, role, context.path_in_resource, Map.keys(entry))
    |> Map.merge(entry)
  end

  def mount_resource(document, _base, _relocations) when is_map(document), do: document

  def mount_resource(document, base, _relocations) when is_boolean(document) do
    %{"$id" => base, "$ref" => "#/$defs/value", "$defs" => %{"value" => document}}
  end

  # Remounting a visible anchor with its owner's $id would replace the whole
  # embedded resource with the anchor leaf during standalone compilation.
  def anchor_groups(bundle, anchors) do
    base = URIUtil.resource_base(bundle["$id"])
    embedded = for {uri, anchor} <- anchors, anchor.base not in ["", base], do: uri

    remaining =
      case embedded do
        [] -> anchors
        uris ->
          {visible, _refs} = ScopeScanner.scan_schema(bundle)
          Map.drop(anchors, Enum.filter(uris, &Map.has_key?(visible, &1)))
      end

    if map_size(remaining) == 0, do: {:ok, %{}}, else: {:ok, %{[] => remaining}}
  end

  def mount_anchor(target, base, bundle_base, _uri) when base in ["", bundle_base], do: target
  def mount_anchor(target, base, _bundle_base, _uri), do: Map.put(target, "$id", base)
end
