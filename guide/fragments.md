# Schema Fragments, Bundling, and OpenAPI

A schema inside an OpenAPI document can refer to other components. Extracting just the schema map changes the root of local JSON Pointers. Instead, pass the whole document and select the schema with `:entry`.

| Goal | API | Success result |
| --- | --- | --- |
| Validate a complete schema | `JSONSchex.compile/2` | `{:ok, compiled_schema}` |
| Validate one entry in a larger document | `JSONSchex.compile_fragment/2` | `{:ok, compiled_schema}` |
| Export that entry and its dependencies | `JSONSchex.bundle_fragment/2` | `{:ok, raw_schema}` (map or boolean) |
| Replace selected references without compiling a schema | `JSONSchex.Ref.resolve_selected/2` | `{:ok, resolved_document}` |

## Compile an OpenAPI component

In this OpenAPI 3.1 excerpt, the `User` component depends on its sibling `Name`. The pointer starts at the document root, not at `User`:

```elixir
document = %{
  "components" => %{
    "schemas" => %{
      "Name" => %{"type" => "string", "minLength" => 1},
      "User" => %{
        "type" => "object",
        "required" => ["name"],
        "properties" => %{"name" => %{"$ref" => "#/components/schemas/Name"}}
      }
    }
  }
}

{:ok, user} = JSONSchex.compile_fragment(document, entry: "#/components/schemas/User")
:ok = JSONSchex.validate(user, %{"name" => "Ada"})
{:error, [%{rule: :minLength, path: ["name"]}]} = JSONSchex.validate(user, %{"name" => ""})
```

For a document known at compile time, `JSONSchex.Schema.compile_fragment!/2` embeds the compiled result. See [compile-time validators](defvalidator.md).

### Entry, base URI, and draft

- `:entry` can be a JSON Pointer such as `"#/components/schemas/User"` or `"/components/schemas/User"`. Use `"#"` for the root.
- A URI or path before the fragment, as in `"/api/openapi.yaml#/components/schemas/User"`, supplies the starting base when `:base_uri` is omitted. You still pass the decoded document. Use an absolute URI or path to resolve relative external references against a directory.
- A recognized `$schema` at the **document root** selects the draft. Otherwise pass `draft: "draft7"` for Draft 7 or use the Draft 2020-12 default. A nested `$schema` does not switch drafts. See [draft selection](dialect_and_vocabulary.md#draft-selection).
- An enclosing `$id` can establish a new resource. Local pointers then start at that resource's root. Anchors are scoped to their resource; a Draft 2020-12 `$dynamicRef` can select an overriding dynamic anchor in the caller's scope.

## Bundle for standalone validation

Use a bundle when you want to serialize a raw schema or resolve external dependencies before serving requests. Here the loader runs during bundling. Recompiling and validating the result needs neither the original document nor the loader:

```elixir
document = %{"schema" => %{"$ref" => "name.json"}}

loader = fn
  "https://example.com/api/name.json" -> {:ok, %{"type" => "string"}}
  _uri -> {:error, :not_found}
end

{:ok, bundle} =
  JSONSchex.bundle_fragment(document,
    entry: "https://example.com/api/openapi.json#/schema",
    loader: loader
  )

{:ok, schema} = JSONSchex.compile(bundle)
true = JSONSchex.valid?(schema, "Ada")
false = JSONSchex.valid?(schema, 42)
```

Bundling follows references reachable from the selected entry. An unrelated example or unused definition does not by itself trigger an external fetch. The [loader contract](loader.md#loader-contract) also supports `{:ok, %{document: schema, base_uri: uri}}` for a changed retrieval base. The wrapper keys are atoms and `:base_uri` is optional.

Compile the **entire** bundle using the same draft and assertion settings. In particular, pass `draft: "draft7"` again if the returned schema does not declare Draft 7. A bundle stores schema data, not your runtime options.

### Generated definitions and compact bundles

JSONSchex may store resources and anchors under `definitions` (Draft 7) or `$defs` (Draft 2020-12). Generated `jsonschex_` keys avoid collisions with existing definitions but are not stable addresses. Refer to resources by `$id` and anchors rather than constructing pointers to generated keys.

Draft 2020-12 defaults to `compact: true`. A nested resource copied into a generated anchor definition can omit a duplicate extension field once its target is mounted under `$defs`. The contract is validation of the **selected entry**, not preservation of every possible future pointer into that copy.

If a downstream schema will add a reference such as `child.json#/x/leaf` into an otherwise unused extension, pass `compact: false` to `JSONSchex.bundle_fragment/2` to retain the previous layout. This option does not change Draft 7, direct fragment compilation, or which external documents are fetched.

Compaction is not a size limit. Deeply nested resources can still duplicate subtrees when serialized. For untrusted documents, restrict loader destinations, bound input sizes and fetches, and budget for both bundle construction and encoded output.

## Resolve selected references without validation

Use `JSONSchex.Ref.resolve_selected/2` for document transformations, such as expanding an OpenAPI parameter while leaving schema references intact. The required `:select` function receives the path to the **map containing** `$ref` and the map itself:

```elixir
document = %{
  "parameter" => %{"$ref" => "#/components/parameters/UserId"},
  "components" => %{
    "parameters" => %{
      "UserId" => %{"name" => "id", "in" => "query", "schema" => %{"$ref" => "#/components/schemas/Id"}}
    },
    "schemas" => %{"Id" => %{"type" => "integer"}}
  }
}

select = fn path, _node -> path == ["parameter"] end
{:ok, resolved} = JSONSchex.Ref.resolve_selected(document, select: select)
"id" = resolved["parameter"]["name"]
%{"$ref" => "#/components/schemas/Id"} = resolved["parameter"]["schema"]
```

Selected maps are replaced by their targets. Unselected references remain, but the resolver still walks their sibling values. When inlining external content, it rebases preserved descendant references against the loaded resource's effective base, including nested `$id` boundaries. Use `:base_uri` and `:loader` as above. Failures return `{:error, %JSONSchex.Ref.Error{}}` rather than validation errors.
