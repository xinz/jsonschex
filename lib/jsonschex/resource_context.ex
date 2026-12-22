defmodule JSONSchex.ResourceContext do
  @moduledoc false

  alias JSONSchex.URIUtil

  @type t :: %{
          target: term(),
          resource: term(),
          resource_base: String.t() | nil,
          path_in_resource: [String.t()],
          inherited_base: String.t() | nil,
          resources: [{map(), String.t() | nil}]
        }

  @doc false
  @spec resolve(term(), String.t() | nil, String.t() | nil, keyword()) :: {:ok, t()} | :error
  def resolve(document, initial_base, fragment, opts \\ []) do
    with {:ok, tokens} <- decode_tokens(fragment) do
      resolve_path(document, initial_base, tokens, opts)
    else
      _ -> :error
    end
  end

  @doc false
  @spec resolve_path(term(), String.t() | nil, [String.t()], keyword()) :: {:ok, t()} | :error
  def resolve_path(document, initial_base, tokens, opts \\ []) do
    root = {document, initial_base, tokens}
    # Compilers need the full source ID; bundle references need the pointer owner.
    scope = {Keyword.get(opts, :draft, "draft2020_12"), Keyword.get(opts, :base_mode, :source)}
    walk(document, tokens, initial_base, root, [], scope)
  end

  defp decode_tokens(nil), do: {:ok, []}
  defp decode_tokens(fragment) when is_binary(fragment) do
    ExJSONPointer.decode_path(URIUtil.fragment_to_ref(fragment))
  end

  defp walk(value, [], current_base, root, resources, scope) do
    {_, {resource, resource_base, path}, resources} =
      enter_resource(value, [], current_base, root, resources, scope)

    {:ok,
     %{
       target: value,
       resource: resource,
       resource_base: resource_base,
       path_in_resource: path,
       inherited_base: current_base,
       resources: Enum.reverse(resources)
     }}
  end

  defp walk(map, [token | rest] = path, current_base, root, resources, scope) when is_map(map) do
    {base, root, resources} = enter_resource(map, path, current_base, root, resources, scope)

    case Map.fetch(map, token) do
      {:ok, value} -> walk(value, rest, base, root, resources, scope)
      :error -> :error
    end
  end

  defp walk(list, [token | rest], current_base, root, resources, scope) when is_list(list) do
    # Match ExJSONPointer's array lookup, including indexes relative to the end.
    case Integer.parse(token) do
      {index, ""} ->
        case Enum.fetch(list, index) do
          {:ok, value} -> walk(value, rest, current_base, root, resources, scope)
          :error -> :error
        end

      _ ->
        :error
    end
  end

  defp walk(_value, _tokens, _current_base, _root, _resources, _scope), do: :error

  # Retain the declaration for anchor discovery even when it does not change
  # the resource from which descendant pointers are resolved.
  defp enter_resource(value, path, base, root, resources, {draft, mode}) do
    case resource_id(value, draft) do
      id when is_binary(id) ->
        new_base =
          if mode == :reference or draft == "draft2020_12",
            do: reference_base(value, base, draft),
            else: URIUtil.resolve(base, id)

        root =
          if URIUtil.base(id) == "" or URIUtil.same_base?(new_base, base),
            do: root,
            else: {value, base, path}

        {new_base, root, [{value, base} | resources]}

      _ ->
        {base, root, resources}
    end
  end

  # In Draft 7, #other names a node inside c#tag without replacing c#tag as
  # the private pointer root. Metadata indexing still needs the full anchor URI.
  @doc false
  def reference_base(%{"$id" => "#" <> _}, parent, "draft7"), do: URIUtil.strip_empty_fragment(parent)
  def reference_base(%{"$id" => ""}, parent, "draft7"), do: URIUtil.strip_empty_fragment(parent)
  def reference_base(schema, parent, draft), do: effective_base(schema, parent, draft)

  @doc false
  def effective_base(schema, parent, draft) do
    case resource_id(schema, draft) do
      id when is_binary(id) ->
        parent |> URIUtil.resolve(id) |> URIUtil.strip_empty_fragment()
      _ ->
        URIUtil.strip_empty_fragment(parent)
    end
  end

  defp resource_id(%{"$ref" => _}, "draft7"), do: nil
  defp resource_id(map, _draft) when is_map(map), do: Map.get(map, "$id")
  defp resource_id(_value, _draft), do: nil
end
