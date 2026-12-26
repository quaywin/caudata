defmodule Caudata.SignalHandler do
  @moduledoc """
  Handles OS signals (SIGHUP, SIGTERM) when running in terminal (TUI) mode,
  closing supervised server workers within a bounded deadline before halting
  so remote SSH streaming channels exit cleanly without freezing the VM.
  """
  @behaviour :gen_event

  @shutdown_timeout_ms 1_500

  def init(state), do: {:ok, state}

  def handle_event(signal, state) when signal in [:sighup, :sigterm] do
    spawn(fn -> stop_servers_and_halt(@shutdown_timeout_ms) end)
    {:ok, state}
  end

  def handle_event(_event, state), do: {:ok, state}
  def handle_call(_request, state), do: {:ok, :ok, state}
  def handle_info(_info, state), do: {:ok, state}
  def terminate(_reason, _state), do: :ok

  @doc """
  Stops all supervised server workers with a hard deadline and then halts the VM.
  """
  def stop_servers_and_halt(timeout_ms \\ @shutdown_timeout_ms) do
    try do
      Process.register(self(), :caudata_shutdown_guard)

      _ =
        spawn(fn ->
          Process.sleep(timeout_ms + 250)
          System.halt(0)
        end)

      try do
        Caudata.ServerSupervisor.stop_all_workers(timeout_ms)
      catch
        _, _ -> :ok
      end

      System.halt(0)
    rescue
      ArgumentError -> :already_shutting_down
    end
  end
end
