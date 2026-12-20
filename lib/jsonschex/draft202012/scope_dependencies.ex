defmodule JSONSchex.Draft202012.ScopeDependencies do
  @moduledoc false

  # Only names read downstream can distinguish two paths to a target. Keep
  # edges even on cache hits so every caller inherits the target's reads.
  defstruct needed: %{}, parents: %{}, reads: [], merged: %{}

  def names(deps, key), do: Map.keys(Map.get(deps.needed, key, %{}))

  def record_edge(deps, nil, _key, _read), do: deps

  def record_edge(deps, caller, key, read) do
    parents = Map.update(deps.parents, key, [caller], &[caller | &1])
    reads = if read, do: [{caller, read} | deps.reads], else: deps.reads
    %{deps | parents: parents, reads: reads}
  end

  # Unlike the scanner, bundling can invoke a loader. Propagate dynamic anchor
  # dependencies during depth-first traversal so an override can register
  # embedded resources before subsequent siblings reference them.
  def follow_edge(deps, nil, _key, _read), do: {:ok, deps}

  def follow_edge(deps, caller, key, read) do
    deps = record_edge(deps, caller, key, read)
    reads = Enum.reduce(names(deps, key), deps.reads, &[{caller, &1} | &2])
    case propagate_reads(reads, deps.parents, deps.needed, deps.merged, false) do
      {:ok, needed} -> {:ok, %{deps | reads: [], needed: needed}}
      {:retry, needed} -> {:retry, %__MODULE__{needed: needed}}
    end
  end

  # A back edge can merge paths before the first dynamic read in a cycle.
  def merged(deps, key), do: %{deps | merged: Map.put(deps.merged, key, true)}

  def refine(%{merged: merged, reads: reads}) when map_size(merged) == 0 or reads == [], do: :done

  def refine(%{needed: needed} = deps) do
    # Recompute over this pass's edges: a new override can add a caller to an
    # old target. Only retry if a merged target gained a dependency.
    {:ok, reads} = propagate_reads(deps.reads, deps.parents, %{}, %{}, false)
    expanded = Map.merge(needed, reads, fn _, old, new -> Map.merge(old, new) end)

    if Enum.any?(deps.merged, fn {key, _} -> expanded[key] != needed[key] end) do
      {:retry, %__MODULE__{needed: expanded}}
    else
      :done
    end
  end

  # Finish propagating known reads before retrying, or each merged ancestor
  # can force a separate traversal. This worklist never invokes the loader.
  defp propagate_reads([], _parents, needed, _merged, true), do: {:retry, needed}
  defp propagate_reads([], _parents, needed, _merged, false), do: {:ok, needed}

  defp propagate_reads([{key, name} | rest], parents, needed, merged, retry?) do
    names = Map.get(needed, key, %{})

    if Map.has_key?(names, name) do
      propagate_reads(rest, parents, needed, merged, retry?)
    else
      rest = Enum.reduce(Map.get(parents, key, []), rest, &[{&1, name} | &2])
      needed = Map.put(needed, key, Map.put(names, name, true))
      propagate_reads(rest, parents, needed, merged, retry? or Map.has_key?(merged, key))
    end
  end
end
