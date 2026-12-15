defmodule JSONSchex.Compiler.Fragment.Layout.Draft202012 do
  @moduledoc false

  alias JSONSchex.Compiler.Fragment.ReferenceRewrite

  # Draft 2020-12 evaluates $ref siblings, so the entry can share the root
  # with generated definitions without moving any pointer targets.
  def defs_key(), do: "$defs"
  def anchor_groups(_bundle, anchors), do: {:ok, %{[] => anchors}}
  def effective_entry(entry), do: entry
  def definitions_owner(%{"$defs" => _} = entry, _resource), do: entry
  def definitions_owner(_entry, resource), do: resource
  def plan(_document, _base, _context, _entry, _external, _reached), do: {%{}, []}

  def build_root(document, entry, context, rewrite) do
    entry = ReferenceRewrite.rewrite(entry, context.inherited_base, rewrite, :schema)

    cond do
      context.path_in_resource == [] ->
        entry

      map_size(rewrite.redirects) == 0 ->
        Map.merge(context.resource, entry)

      true ->
        # Rewrite separately: OpenAPI slots in the containing document can
        # be ordinary extension names in the selected schema.
        role = if context.resource === document, do: :document, else: :schema

        context.resource
        |> ReferenceRewrite.object(context.resource_base, rewrite, role, context.path_in_resource, Map.keys(entry))
        |> Map.merge(entry)
    end
  end

  def mount_resource(document, _base, _relocations) when is_map(document), do: document

  def mount_resource(document, base, _relocations) when is_boolean(document) do
    %{"$id" => base, "$ref" => "#/$defs/value", "$defs" => %{"value" => document}}
  end

  def mount_anchor(target, base, bundle_base, _uri) when base in ["", bundle_base], do: target
  def mount_anchor(target, base, _bundle_base, _uri), do: Map.put(target, "$id", base)
end
