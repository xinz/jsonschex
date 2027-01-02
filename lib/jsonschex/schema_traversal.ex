defmodule JSONSchex.SchemaTraversal do
  @moduledoc false

  @single_schema_keywords [
    "additionalProperties",
    "contains",
    "contentSchema",
    "items",
    "not",
    "propertyNames",
    "unevaluatedItems",
    "unevaluatedProperties"
  ]
  @schema_map_keywords ["dependentSchemas", "patternProperties", "properties"]
  @schema_list_keywords ["allOf", "anyOf", "oneOf", "prefixItems"]
  @definition_keywords ["$defs", "definitions"]
  @conditional_keywords ["if", "then", "else"]

  @document_schema_map_keywords @schema_map_keywords ++ @definition_keywords
  @document_single_schema_keywords @single_schema_keywords ++ @conditional_keywords ++ ["additionalItems"]
  @string_value_keywords ~w(
    $id $schema $ref $dynamicRef $anchor $dynamicAnchor $comment
    type title description format pattern contentEncoding contentMediaType
  )
  @numeric_value_keywords ~w(
    minimum maximum exclusiveMinimum exclusiveMaximum multipleOf
    minLength maxLength minItems maxItems minContains maxContains
    minProperties maxProperties
  )
  @list_value_keywords ~w(required enum examples)
  @boolean_value_keywords ~w(uniqueItems readOnly writeOnly deprecated)
  # Extension keys are common in document scans. Classify each key once instead
  # of testing it against every keyword group before rejecting it. Matching
  # literal keys before this lookup can allocate a binary match context per key.
  @candidate_shapes (for {shape, keys} <- [
                           string: @string_value_keywords,
                           schema_map: ["dependencies" | @document_schema_map_keywords],
                           list: @schema_list_keywords ++ @list_value_keywords,
                           schema: @document_single_schema_keywords,
                           number: @numeric_value_keywords,
                           boolean: @boolean_value_keywords,
                           dependent_required: ["dependentRequired"],
                           vocabulary: ["$vocabulary"],
                           const: ["const"]
                         ],
                         key <- keys, into: %{}, do: {key, shape})

  @instance_values ~w(const default)
  @instance_lists ~w(examples enum)

  @doc false
  def instance_keyword?(key), do: key in @instance_values or key in @instance_lists

  @doc false
  def instance_annotation?(key, value), do: key in @instance_values or (key in @instance_lists and is_list(value))

  # A response's `description` can look schema-like, but only a document node
  # starts an OpenAPI path. In a known schema these names are extensions.
  @doc false
  def document_child_role(role, schema_context?, key, value \\ nil)
  def document_child_role(:document, _, "components", _), do: :components
  def document_child_role(:components, _, "schemas", _), do: :schema_map
  def document_child_role(:components, _, "responses", value) when is_map(value), do: :named_responses

  # Lists propagate their role to each element. Named collections instead have
  # an extra level whose keys are arbitrary parameter or header names.
  def document_child_role(:document, _, "parameters", value) when is_list(value), do: :parameter_or_header
  def document_child_role(:components, _, "parameters", value) when is_map(value),
    do: :named_parameters_or_headers
  def document_child_role(role, _, "headers", value) when role in [:document, :components] and is_map(value),
    do: :named_parameters_or_headers

  def document_child_role(role, _, "content", _) when role in [:document, :parameter_or_header], do: :content
  def document_child_role(:content, _, _media_type, _), do: :media_type
  def document_child_role(role, _, "schema", _) when role in [:media_type, :parameter_or_header], do: :schema
  def document_child_role(_, true, "dependencies", _), do: :dependencies_map
  def document_child_role(_, true, key, _) when key in @document_schema_map_keywords, do: :schema_map

  def document_child_role(_, true, key, _)
      when key in @schema_list_keywords or key in @document_single_schema_keywords,
      do: :schema

  def document_child_role(_, _, _key, _value), do: :document

  # Explicit entry selection takes precedence over the enclosing collection.
  @doc false
  defguard is_named_map(role, entries, path)
           when role in [:schema_map, :dependencies_map, :named_parameters_or_headers, :named_responses] and
                  is_map(entries) and path != []

  # Property dependencies are lists of names, not schemas.
  @doc false
  defguard is_traversable_entry(role, child) when role != :dependencies_map or is_map(child)

  @doc false
  def named_child_role(:named_responses), do: :document
  def named_child_role(:named_parameters_or_headers), do: :parameter_or_header
  def named_child_role(role) when role in [:schema_map, :dependencies_map], do: :schema

  # An empty path marks the selected schema; nil means this branch is off route.
  @doc false
  def child_path([key | rest], key), do: rest
  def child_path(_path, _key), do: nil

  @doc false
  def list_path(list, [token | rest]) do
    case Integer.parse(token) do
      {index, ""} ->
        index = if index < 0, do: length(list) + index, else: index
        [index | rest]

      _ -> nil
    end
  end

  def list_path(_list, _path), do: nil

  @doc false
  def reduce_document_list(list, path, acc, reducer) do
    case list_path(list, path) do
      nil ->
        Enum.reduce(list, acc, fn item, inner_acc -> reducer.(item, nil, inner_acc) end)

      indexed_path ->
        list
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {item, i}, inner_acc ->
          reducer.(item, child_path(indexed_path, i), inner_acc)
        end)
    end
  end

  # Known schema slots and explicit entries take precedence over shape inference.
  @doc false
  @spec schema_context?(term(), atom(), String.t()) :: boolean()
  def schema_context?(value, role, draft \\ "draft2020_12")
  def schema_context?(_value, :schema, _draft), do: true
  def schema_context?(value, _role, "draft7"), do: JSONSchex.Draft7.ScopeRules.schema_candidate?(value)
  def schema_context?(value, _role, _draft), do: schema_candidate?(value)

  @doc false
  def schema_candidate?(map) when is_map(map) do
    Enum.any?(map, fn {key, value} ->
      case Map.get(@candidate_shapes, key) do
        :string -> is_binary(value) or (key == "type" and is_list(value))
        :schema_map -> schema_map_candidate?(key, value)
        :list -> is_list(value)
        :schema -> is_map(value) or is_boolean(value) or (key == "items" and is_list(value))
        :number -> is_number(value)
        :boolean -> is_boolean(value)
        :dependent_required -> is_map(value) and Enum.all?(value, fn {_k, v} -> is_list(v) end)
        :vocabulary -> is_map(value) and Enum.all?(value, fn {_k, v} -> is_boolean(v) end)
        # Unlike `const`, `default` alone may name an OpenAPI response.
        :const -> true
        nil -> false
      end
    end)
  end

  def schema_candidate?(_), do: false

  defp schema_map_candidate?(keyword, value) when is_map(value) do
    Enum.all?(value, fn {_name, child} ->
      is_map(child) or is_boolean(child) or (keyword == "dependencies" and is_list(child))
    end)
  end

  defp schema_map_candidate?(_keyword, _value), do: false

  @doc false
  def active_subschemas(schema) when is_map(schema) do
    single_subschemas = schemas_at_keys(schema, @single_schema_keywords)
    map_subschemas = schema_map_subschemas(schema, @schema_map_keywords)
    list_subschemas = schema_list_subschemas(schema, @schema_list_keywords)

    conditional_subschemas =
      if schema?(Map.get(schema, "if")) do
        schemas_at_keys(schema, @conditional_keywords)
      else
        []
      end

    dependency_subschemas = schema |> Map.get("dependencies", %{}) |> schema_map_values()

    Enum.concat([
      conditional_subschemas,
      list_subschemas,
      map_subschemas,
      single_subschemas,
      dependency_subschemas
    ])
  end

  def active_subschemas(_schema), do: []

  @doc false
  # A three-argument reducer receives (child, relative_path, acc). Keep the
  # ordinary two-argument traversal free of path and array-index allocation.
  def reduce_scope_subschemas(schema, acc, reducer, draft \\ "draft2020_12")

  def reduce_scope_subschemas(schema, acc, reducer, draft) when is_map(schema) do
    acc = reduce_schema_lists(schema, @schema_list_keywords, acc, reducer)
    acc = reduce_schema_maps(schema, @schema_map_keywords ++ @definition_keywords, acc, reducer)
    acc = reduce_schemas_at_keys(schema, @single_schema_keywords ++ @conditional_keywords, acc, reducer)
    acc = reduce_schema_map(Map.get(schema, "dependencies"), "dependencies", acc, reducer)

    case Map.get(schema, "items") do
      items when is_list(items) ->
        acc = reduce_schema_list(items, "items", acc, reducer)

        if draft == "draft7" do
          reduce_schema(Map.get(schema, "additionalItems"), "additionalItems", acc, reducer)
        else
          acc
        end

      _ ->
        acc
    end
  end

  def reduce_scope_subschemas(_schema, acc, _reducer, _draft), do: acc

  defp schemas_at_keys(schema, keywords) do
    keywords
    |> Enum.map(&Map.get(schema, &1))
    |> Enum.filter(&schema?/1)
  end

  defp schema_map_subschemas(schema, keywords) do
    Enum.flat_map(keywords, fn keyword ->
      schema
      |> Map.get(keyword, %{})
      |> schema_map_values()
    end)
  end

  defp schema_list_subschemas(schema, keywords) do
    Enum.flat_map(keywords, fn keyword ->
      schema
      |> Map.get(keyword, [])
      |> schema_list_values()
    end)
  end

  defp reduce_schema_lists(schema, keywords, acc, reducer) do
    Enum.reduce(keywords, acc, fn keyword, inner_acc ->
      reduce_schema_list(Map.get(schema, keyword), keyword, inner_acc, reducer)
    end)
  end

  defp reduce_schema_maps(schema, keywords, acc, reducer) do
    Enum.reduce(keywords, acc, fn keyword, inner_acc ->
      reduce_schema_map(Map.get(schema, keyword), keyword, inner_acc, reducer)
    end)
  end

  defp reduce_schemas_at_keys(schema, keywords, acc, reducer) do
    Enum.reduce(keywords, acc, fn keyword, inner_acc ->
      reduce_schema(Map.get(schema, keyword), keyword, inner_acc, reducer)
    end)
  end

  defp reduce_schema_map(value, keyword, acc, reducer) when is_map(value) and is_function(reducer, 3) do
    Enum.reduce(value, acc, fn {key, child}, inner ->
      if schema?(child), do: reducer.(child, [keyword, key], inner), else: inner
    end)
  end

  defp reduce_schema_map(value, _keyword, acc, reducer) when is_map(value) do
    value
    |> Map.values()
    |> Enum.reduce(acc, fn subschema, inner_acc ->
      reduce_schema(subschema, inner_acc, reducer)
    end)
  end

  defp reduce_schema_map(_value, _keyword, acc, _reducer), do: acc

  defp reduce_schema_list(value, keyword, acc, reducer) when is_list(value) and is_function(reducer, 3) do
    {result, _} = Enum.reduce(value, {acc, 0}, fn child, {inner, index} ->
      next = if schema?(child), do: reducer.(child, [keyword, index], inner), else: inner
      {next, index + 1}
    end)

    result
  end

  defp reduce_schema_list(value, _keyword, acc, reducer) when is_list(value) do
    Enum.reduce(value, acc, fn subschema, inner_acc ->
      reduce_schema(subschema, inner_acc, reducer)
    end)
  end

  defp reduce_schema_list(_value, _keyword, acc, _reducer), do: acc

  defp reduce_schema(child, keyword, acc, reducer) when is_function(reducer, 3) do
    if schema?(child), do: reducer.(child, [keyword], acc), else: acc
  end

  defp reduce_schema(child, _keyword, acc, reducer), do: reduce_schema(child, acc, reducer)

  defp reduce_schema(subschema, acc, reducer) when is_map(subschema) or is_boolean(subschema),
    do: reducer.(subschema, acc)

  defp reduce_schema(_value, acc, _reducer), do: acc

  defp schema_map_values(value) when is_map(value) do
    value
    |> Map.values()
    |> Enum.filter(&schema?/1)
  end

  defp schema_map_values(_value), do: []

  defp schema_list_values(value) when is_list(value), do: Enum.filter(value, &schema?/1)
  defp schema_list_values(_value), do: []

  defp schema?(value), do: is_map(value) or is_boolean(value)
end
