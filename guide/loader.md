# Loader and Remote $ref Guide

JSONSchex uses the same loader for external `$ref` resources and custom meta-schemas identified by `$schema`.

## Overview

JSONSchex supports:

- Remote `$ref` resolution
- `$schema` resolution when a meta-schema needs to be fetched
- `$id`-based base URI scoping for nested schemas

Remote fetching is **opt-in** via the `:loader` option passed to `JSONSchex.compile/2` or `JSONSchex.compile_fragment/2`.

## Loader contract

Your loader is a function that receives a URI string and returns one of:

- `{:ok, schema}` — a decoded schema (map or boolean)
- `{:ok, %{document: schema}}` — the same schema in a wrapper
- `{:ok, %{document: schema, base_uri: base_uri}}` — a wrapper with an explicit base URI or path (string)
- `{:error, reason}` — a loading failure

Only the atom keys `:document` and `:base_uri` denote wrapper metadata. String keys such as `"document"` and `"base_uri"` are ordinary JSON content.

For an external resource, JSONSchex resolves nested relative `$ref` values against the wrapper's optional `:base_uri`. If omitted, the starting base is the URI passed to the loader.

For a custom Draft 2020-12 meta-schema, JSONSchex reads `$vocabulary` from the root of the decoded meta-schema, not from the wrapper. All three success forms enable the same vocabularies and reject the same unsupported required vocabularies. See the [custom meta-schema example](dialect_and_vocabulary.md#example-2-using-a-custom-meta-schema).

### Minimal example

```elixir
# Assuming you have a schema that references external schemas
schema = %{
  "type" => "object",
  "properties" => %{
    "user" => %{"$ref" => "https://example.com/user.json"}
  }
}

loader = fn uri ->
  case MySchemaStore.fetch(uri) do
    {:ok, json_string} -> Jason.decode(json_string)
    {:error, reason} -> {:error, reason}
  end
end

{:ok, compiled} =
  JSONSchex.compile(schema, loader: loader, base_uri: "https://example.com/root.json")
```

### HTTP-based loader example

For production use, you'll typically want to load schemas over HTTP. Here's a more complete example using [`Req`](https://hex.pm/packages/req):

```elixir
defmodule MyApp.SchemaLoader do
  @moduledoc """
  Loads JSON Schemas from HTTP URLs with caching.
  """

  # Simple in-memory cache using Agent
  def start_link do
    Agent.start_link(fn -> %{} end, name: __MODULE__)
  end

  def loader(uri) do
    # Check cache first
    case Agent.get(__MODULE__, &Map.get(&1, uri)) do
      nil ->
        # Not cached, fetch from HTTP
        fetch_and_cache(uri)

      cached_schema ->
        {:ok, cached_schema}
    end
  end

  defp fetch_and_cache(uri) do
    case Req.get(uri,
           headers: [{"accept", "application/json"}]
         ) do
      {:ok, %Req.Response{status: 200, body: schema}} when is_map(schema) ->
        Agent.update(__MODULE__, &Map.put(&1, uri, schema))
        {:ok, schema}

      {:ok, %Req.Response{status: status}} ->
        {:error, "HTTP #{status}"}

      {:error, reason} ->
        {:error, reason}
    end
  end
end

# Usage
MyApp.SchemaLoader.start_link()

schema = %{
  "$ref" => "https://json-schema.org/draft/2020-12/schema"
}

{:ok, compiled} = JSONSchex.compile(schema, loader: &MyApp.SchemaLoader.loader/1)
```

**Important considerations for HTTP loaders:**

- Always set timeouts to avoid hanging on slow responses
- Implement caching to avoid repeated fetches of the same schema
- Handle HTTP errors gracefully (404, 500, network failures)
- Consider validating fetched schemas before returning them
- Be mindful of infinite recursion if schemas reference each other circularly

## When the loader is called

The loader is invoked when:

1. A `$ref` points to a **remote URI** that is not already in the registry.
2. A `$schema` URI must be loaded to resolve dialect and `$vocabulary` (if a loader is provided).

If no loader is supplied, JSONSchex skips remote fetches and proceeds with defaults where possible.

## Remote $ref resolution flow

At a high level:

1. Resolve the `$ref` against the current base URI.
2. Check the local registry for a match.
3. If the ref is remote and not in the registry, call the loader.
4. Compile the remote schema and merge its registry into the root context.
5. Continue validation from the referenced fragment, if any.

A loader asked for `https://fetch.example/tree.json` may return a schema whose `$id` is `https://schemas.example/tree.json`.
If a nested reference uses `https://fetch.example/tree.json#pick` again, JSONSchex reuses the loaded resource and looks up `#pick` under its canonical `$id`.
In Draft 2020-12, if that name was declared with `$dynamicAnchor`, `$dynamicRef` selects the outermost matching dynamic anchor in the caller's scope. A plain `$anchor` stays static.
This reuse is local to the reference traversal; separate `validate/2` or `valid?/2` calls do not share this cache.

## :base_uri option and $id interaction

Understanding how `:base_uri` and `$id` interact is crucial for correct reference resolution:

### Base URI Resolution

- The `:base_uri` option sets the starting point for resolving relative references at compile time
- Each `$id` in a nested schema updates the base URI for that subtree
- Anchors like `$anchor` and `$dynamicAnchor` are registered under the current base URI

Use an absolute URI or an absolute filesystem path when relative references should inherit a directory. With a relative base such as `dir/root.json`, an external reference like `../peer.json` is passed to the loader as `../peer.json`, without expanding it against the working directory. A local reference such as `#item` still identifies `dir/root.json#item`.

### Fragment Encoding

- **JSON Pointer fragments** (leading `/` or `%2F`/`%2f`, such as `#/$defs/a%2Fb` or `#%2F$defs%2Ffoo`) are percent-decoded once per RFC 6901 during pointer resolution.
- **Named anchor fragments** (`$anchor`, `$dynamicAnchor`, and Draft 7 fragment `$id`s) are matched verbatim against the declared name without RFC 3986 percent-encoding normalization (for example, `#%6Fk` does not match `$anchor: "ok"`), consistent with simple string URI comparison used for `$id` and `$ref` base URIs.

### Scoping Rules

When JSONSchex encounters a schema with an `$id`:

1. **Relative `$id`** — Resolved against the current base URI to create a new absolute base
2. **Absolute `$id`** — Becomes the new base URI for that schema and its children
3. **No `$id`** — Inherits the parent's base URI

**Example:**

```elixir
schema = %{
  "$id" => "https://example.com/root",
  "$defs" => %{
    "user" => %{
      "$id" => "schemas/user",  # Resolves to https://example.com/schemas/user
      "$anchor" => "userSchema",
      "type" => "object"
    },
    "admin" => %{
      "$id" => "https://other.com/admin",  # Absolute, replaces base
      "$anchor" => "adminSchema",
      "type" => "object"
    }
  }
}

{:ok, compiled} = JSONSchex.compile(schema)

# References can now use:
# - "https://example.com/schemas/user" or "#/$defs/user" for user schema
# - "https://example.com/schemas/user#userSchema" for anchor
# - "https://other.com/admin" or "#/$defs/admin" for admin schema
# - "https://other.com/admin#adminSchema" for admin anchor
```

### When to set :base_uri

You typically need `:base_uri` when:

1. Your schema uses relative `$ref` values but has no root `$id`
2. You're loading a schema from a URL and want references to resolve relative to that URL
3. You're testing with schemas that expect a specific base context

**Default behavior:** If you don't set `:base_uri` and the schema has no `$id`, references are resolved relative to an empty base, which means only fragment references (`#/...`) and absolute URIs will work.

If you rely on relative references, always set `:base_uri` at compile time. By default, there is no need to set it—the compiler will use the input schema definition to extract the base URI for the entire compiling context.

## Error handling

Return `{:error, reason}` to report a loading failure. The error can surface at different stages:

- When compiling a schema with a custom `$schema` URI, `JSONSchex.compile/2` can return an error if the meta-schema cannot be loaded.
- When resolving a remote `$ref` during validation, `JSONSchex.validate/2` returns a validation error with the URI and reason.

## Caching recommendations

Loaders are called on-demand. For performance, consider caching:

- Remote schema maps keyed by URI
- Compiled schema artifacts if your application lifecycle allows it

## Tips and best practices

- Keep the loader side-effect free and deterministic.
- Validate or sanitize the returned schema map before returning `{:ok, map}`.
- Propagate the same loader for nested resolutions by always passing it to `JSONSchex.compile/2`.
- **Note**: JSONSchex supports `urn:` scheme URIs for schema identification. The `URIUtil` and `Reference` modules both handle URN references specially during resolution.
