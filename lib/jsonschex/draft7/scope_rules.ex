defmodule JSONSchex.Draft7.ScopeRules do
  @moduledoc false

  @schema_map_keywords ~w(properties patternProperties definitions dependencies)
  @schema_list_keywords ~w(allOf anyOf oneOf)
  @single_schema_keywords ~w(additionalProperties contains items not propertyNames if then else)

  @string_value_keywords ~w(
    $id $schema $ref $comment type title description format pattern contentEncoding contentMediaType
  )

  @numeric_value_keywords ~w(
    minimum maximum exclusiveMinimum exclusiveMaximum multipleOf
    minLength maxLength minItems maxItems minProperties maxProperties
  )

  @list_value_keywords ~w(required enum examples)
  @boolean_value_keywords ~w(uniqueItems readOnly writeOnly)

  # These newer-draft names are only used to prune ignored schema annotations,
  # not to register anchors or execute their reference semantics.
  @ignored_scope_keywords ~w(
    $defs $anchor $dynamicAnchor $dynamicRef $vocabulary
    prefixItems dependentSchemas dependentRequired
    contentSchema unevaluatedItems unevaluatedProperties minContains maxContains deprecated
  )

  # This is a shape heuristic, not schema validation. A string-valued "title"
  # can occur in ordinary documents, and a map-valued "$ref" may be a name.
  @doc false
  @spec schema_candidate?(term()) :: boolean()
  def schema_candidate?(map) when is_map(map) do
    Enum.any?(map, fn
      {key, value} when key in @string_value_keywords ->
        is_binary(value) or (key == "type" and is_list(value))

      {key, value} when key in @schema_map_keywords ->
        schema_map_candidate?(key, value)

      {key, value} when key in @schema_list_keywords or key in @list_value_keywords ->
        is_list(value)

      {key, value} when key in @single_schema_keywords ->
        is_map(value) or is_boolean(value) or (key == "items" and is_list(value))

      {key, value} when key in @numeric_value_keywords ->
        is_number(value)

      {key, value} when key in @boolean_value_keywords ->
        is_boolean(value)

      {"const", _value} ->
        true

      _ ->
        false
    end)
  end

  def schema_candidate?(_), do: false

  # Dependencies also permits property-name arrays instead of schemas.
  defp schema_map_candidate?(keyword, value) when is_map(value) do
    Enum.all?(value, fn {_name, child} ->
      is_map(child) or is_boolean(child) or (keyword == "dependencies" and is_list(child))
    end)
  end

  defp schema_map_candidate?(_keyword, _value), do: false

  # Filter discovery only; explicit JSON Pointers still need the raw object.
  @doc false
  @spec schema_for_scope(map()) :: map()
  def schema_for_scope(%{"$ref" => ref}), do: %{"$ref" => ref}

  def schema_for_scope(schema) when is_map(schema) do
    schema = Map.drop(schema, @ignored_scope_keywords)

    if is_list(Map.get(schema, "items")), do: schema, else: Map.delete(schema, "additionalItems")
  end
end
