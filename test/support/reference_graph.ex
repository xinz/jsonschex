defmodule JSONSchex.Test.ReferenceGraph do
  @moduledoc false

  # Each layer adds two resources but doubles the number of paths. The optional
  # probe reads every slot from a separate branch, not downstream of the layers.
  def shared(depth, draft, mode \\ :static) do
    legs = fn i ->
      Map.new(["a", "b"], fn key -> {key, %{"$ref" => key <> to_string(i)}} end)
    end

    defs = for i <- 1..depth, key <- ["a", "b"], into: %{} do
      id = key <> to_string(i)
      child = cond do
        i < depth -> %{"properties" => legs.(i + 1)}
        mode == :static -> %{"type" => "integer"}
        true -> %{"properties" => %{}}
      end
      child = if mode == :static, do: child, else: Map.put(child, "$dynamicAnchor", "slot#{i}")
      {id, Map.put(child, "$id", id)}
    end

    key = if draft == "draft7", do: "definitions", else: "$defs"
    root = %{"$id" => "https://example.test/root.json", key => defs, "properties" => legs.(1)}

    case mode do
      :static -> root
      :anchors -> Map.merge(root, %{"default" => true, "$ref" => "#/default"})
      :dynamic ->
        probe = %{"allOf" => Enum.map(1..depth, &%{"$dynamicRef" => "a#{&1}#slot#{&1}"})}
        Map.merge(root, %{"default" => probe, "$ref" => "#/default"})
    end
  end
end
