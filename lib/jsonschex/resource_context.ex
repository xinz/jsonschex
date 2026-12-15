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
    walk(document, tokens, initial_base, root, [], Keyword.get(opts, :draft, "draft2020_12"))
  end

  defp decode_tokens(nil), do: {:ok, []}
  defp decode_tokens(fragment) when is_binary(fragment) do
    ExJSONPointer.decode_path(URIUtil.fragment_to_ref(fragment))
  end

  defp walk(value, [], current_base, root, resources, draft) do
    {_, {resource, resource_base, path}, resources} =
      enter_resource(value, [], current_base, root, resources, draft)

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

  defp walk(map, [token | rest] = path, current_base, root, resources, draft) when is_map(map) do
    {base, root, resources} = enter_resource(map, path, current_base, root, resources, draft)

    case Map.fetch(map, token) do
      {:ok, value} -> walk(value, rest, base, root, resources, draft)
      :error -> :error
    end
  end

  defp walk(list, [token | rest], current_base, root, resources, draft) when is_list(list) do
    # Match ExJSONPointer's array lookup, including indexes relative to the end.
    case Integer.parse(token) do
      {index, ""} ->
        case Enum.fetch(list, index) do
          {:ok, value} -> walk(value, rest, current_base, root, resources, draft)
          :error -> :error
        end

      _ ->
        :error
    end
  end

  defp walk(_value, _tokens, _current_base, _root, _resources, _draft), do: :error

  # Keep the remaining pointer with its resource root. Fragment-only IDs can
  # change URI inheritance without moving the root or shortening that pointer.
  defp enter_resource(value, path, base, root, resources, draft) do
    case resource_id(value, draft) do
      id when is_binary(id) ->
        new_base = URIUtil.resolve(base, id)
        new_base = if draft == "draft2020_12", do: URIUtil.strip_empty_fragment(new_base), else: new_base

        root =
          if URIUtil.base(id) == "" or URIUtil.same_base?(new_base, base),
            do: root,
            else: {value, base, path}

        {new_base, root, [{value, base} | resources]}

      _ ->
        {base, root, resources}
    end
  end

  # Discovery and rewriting must agree on which IDs can establish a base.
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
