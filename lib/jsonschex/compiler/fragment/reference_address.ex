defmodule JSONSchex.Compiler.Fragment.ReferenceAddress do
  @moduledoc false

  alias JSONSchex.URIUtil

  # Draft 7 can cross a qualified ID without exposing its fragment-free URI.
  # For local pointers the address keeps that full ID as the resource key.
  def resource_key(uri, roots) when is_map_key(roots, uri), do: uri
  def resource_key(uri, _roots), do: URIUtil.resource_base(uri)

  def same_resource?(uri, uri, _roots), do: true
  def same_resource?(left, right, roots), do: resource_key(left, roots) == resource_key(right, roots)

  def local_pointer?(base, "#" <> fragment, roots) when is_map_key(roots, base) do
    (fragment == "" or URIUtil.pointer_fragment?(fragment)) and not is_nil(URIUtil.fragment(base))
  end
  def local_pointer?(_, _, _), do: false

  def visit_address({ref, {:local, base}}), do: {base, URIUtil.fragment(ref)}
  def visit_address({uri, _scope}), do: URIUtil.split_fragment(uri)

  def ref_address(base, ref, roots) do
    if local_pointer?(base, ref, roots) do
      {base, URIUtil.fragment(ref)}
    else
      case URIUtil.resolve(base, ref) do
        # A self-reference by qualified ID follows the same relocation as #.
        ^base when is_map_key(roots, base) -> {base, nil}
        uri -> URIUtil.split_fragment(uri)
      end
    end
  end

  # An exact Draft 7 anchor can be local even when its base URI redirects.
  def redirected_base(base, fragment, redirects, %{draft: "draft7", anchors: anchors})
      when is_map_key(redirects, base) and is_binary(fragment) do
    if Map.has_key?(anchors, URIUtil.join_fragment(base, fragment)), do: base, else: redirects[base]
  end
  def redirected_base(base, _fragment, redirects, _context), do: Map.get(redirects, base, base)
end
