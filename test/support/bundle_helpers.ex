defmodule JSONSchex.Test.BundleHelpers do
  @moduledoc false

  import ExUnit.Assertions, only: [flunk: 1]

  # A broken bundle can re-enter the entry at the same instance location indefinitely.
  def bounded_validation(fun) do
    heap = %{size: 250_000, kill: true, error_logger: false}
    {pid, monitor} = :erlang.spawn_opt(fun, [:monitor, {:max_heap_size, heap}])

    receive do
      {:DOWN, ^monitor, :process, ^pid, :normal} -> :ok
      {:DOWN, ^monitor, :process, ^pid, :killed} ->
        flunk("Validation was killed (heap limit: #{heap.size} words); check for a recursive bundle reference")
      {:DOWN, ^monitor, :process, ^pid, {error, stack}} when is_exception(error) ->
        reraise error, stack
      {:DOWN, ^monitor, :process, ^pid, reason} ->
        flunk("Validation exited unexpectedly: #{inspect(reason)}")
    after
      1_000 ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        flunk("Validation did not terminate within 1 second")
    end
  end
end
