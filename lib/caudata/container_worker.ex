defmodule Caudata.ContainerWorker do
  use GenServer, restart: :temporary
  require Logger
  alias Caudata.LogStore

  defstruct [
    :profile_id,
    :container_id,
    :source_id,
    :container_name,
    :image,
    :status,
    :state,
    :conn_ref,
    :channel_id,
    :ssh_client,
    :tail_limit,
    :channel_opened_at,
    :pending_logs,
    :flush_timer,
    :password,
    :reconnecting_stream,
    :should_stream,
    :reconnect_timer,
    :reconnect_delay,
    :stream_channel,
    :pool,
    :target_capacity,
    :backfill_channel,
    :backfill_status,
    :backfill_logs,
    :backfill_timer,
    :first_ts,
    stopped_logs_fetched: false
  ]

  # Client API

  def start_link({profile_id, container, opts}) do
    GenServer.start_link(__MODULE__, {profile_id, container, opts},
      name: {:via, Registry, {Caudata.ServerRegistry, {:container, profile_id, container.id}}}
    )
  end

  def get_info(pid) do
    GenServer.call(pid, :get_info)
  end

  def start_streaming(pid, conn_ref) do
    GenServer.call(pid, {:start_streaming, conn_ref})
  end

  def start_streaming_async(pid, conn_ref) do
    GenServer.cast(pid, {:start_streaming, conn_ref})
  end

  def stop_streaming(pid) do
    GenServer.call(pid, :stop_streaming)
  end

  def stop_streaming_async(pid) do
    GenServer.cast(pid, :stop_streaming)
  end

  def get_stream_channel(pid) do
    GenServer.call(pid, :get_stream_channel)
  end

  def get_streaming_status(pid) do
    try do
      GenServer.call(pid, :get_streaming_status, 100)
    catch
      :exit, _ -> %{streaming?: false, opened_at: nil, stream_channel: nil}
    end
  end

  def update_container_info(pid, container) do
    GenServer.cast(pid, {:update_container_info, container})
  end

  def update_pool(pid, pool) do
    GenServer.cast(pid, {:update_pool, pool})
  end

  # Callbacks

  @impl true
  def init({profile_id, container, opts}) do
    Process.flag(:trap_exit, true)

    ssh_client =
      Keyword.get(opts, :ssh_client) ||
        Application.get_env(:caudata, :ssh_client, Caudata.SSHClient.Native)

    state = %__MODULE__{
      profile_id: profile_id,
      container_id: container.id,
      source_id: "#{profile_id}/#{container.id}",
      container_name: container.name,
      image: Map.get(container, :image, ""),
      status: Map.get(container, :status, ""),
      state: Map.get(container, :state, ""),
      conn_ref: nil,
      channel_id: nil,
      ssh_client: ssh_client,
      tail_limit: Keyword.get(opts, :initial_tail_limit, Keyword.get(opts, :initial_tail, 1000)),
      channel_opened_at: nil,
      pending_logs: [],
      flush_timer: nil,
      password: Keyword.get(opts, :password),
      reconnecting_stream: false,
      should_stream: false,
      reconnect_timer: nil,
      reconnect_delay: 1000,
      stream_channel: nil,
      pool: Keyword.get(opts, :pool),
      target_capacity: Keyword.get(opts, :target_capacity, 10000),
      backfill_channel: nil,
      backfill_status: if(Keyword.get(opts, :backfill, true), do: :idle, else: :done),
      backfill_logs: [],
      backfill_timer: nil,
      first_ts: nil,
      stopped_logs_fetched: false
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:get_info, _from, state) do
    info = %{
      id: state.container_id,
      name: state.container_name,
      image: state.image,
      status: state.status,
      state: state.state
    }

    {:reply, info, state}
  end

  @impl true
  def handle_call(:get_stream_channel, _from, state) do
    {:reply, state.stream_channel, state}
  end

  @impl true
  def handle_call(:get_streaming_status, _from, state) do
    info = %{
      streaming?: not is_nil(state.channel_id),
      opened_at: state.channel_opened_at,
      stream_channel: state.stream_channel,
      backfill_status: state.backfill_status
    }

    {:reply, info, state}
  end

  @impl true
  def handle_call({:start_streaming, conn_ref}, _from, state) do
    {result, new_state} = do_start_streaming(state, conn_ref)
    {:reply, result, new_state}
  end

  @impl true
  def handle_call(:stop_streaming, _from, state) do
    state = cancel_reconnect_timer(state)
    state = %{state | should_stream: false}
    new_state = close_log_channel(state)
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_cast({:start_streaming, conn_ref}, state) do
    {_result, new_state} = do_start_streaming(state, conn_ref)
    {:noreply, new_state}
  end

  @impl true
  def handle_cast(:stop_streaming, state) do
    state = cancel_reconnect_timer(state)
    state = %{state | should_stream: false}
    new_state = close_log_channel(state)
    {:noreply, new_state}
  end

  @impl true
  def handle_cast({:update_pool, pool}, state) do
    {:noreply, %{state | pool: pool}}
  end

  @impl true
  def handle_cast({:update_container_info, container}, state) do
    new_state = %{
      state
      | container_name: container.name,
        image: Map.get(container, :image, state.image),
        status: Map.get(container, :status, state.status),
        state: Map.get(container, :state, state.state)
    }

    is_stopped =
      new_state.state in ["exited", "stopped", "dead", "paused"] or
        String.starts_with?(new_state.status, "Exited")

    new_state =
      if is_stopped do
        if new_state.channel_id || new_state.reconnect_timer do
          new_state = cancel_reconnect_timer(new_state)
          new_state = %{new_state | should_stream: false}
          close_log_channel(new_state)
        else
          new_state
        end
      else
        %{new_state | stopped_logs_fetched: false}
      end

    {:noreply, new_state}
  end

  @impl true
  def handle_cast({:restart_with_tail_limit, new_limit}, state) do
    Caudata.LogStore.clear_logs(state.source_id)

    # Cancel timer and discard pending logs to ensure a clean restart
    state = cancel_flush_timer(state)
    state = cancel_backfill(state)
    state = %{state | pending_logs: [], backfill_status: :idle}

    conn_ref = state.conn_ref

    if state.stream_channel do
      Caudata.SSH.StreamChannel.stop(state.stream_channel)
    end

    state = %{state | channel_id: nil, stream_channel: nil}

    case start_log_streaming(%{state | tail_limit: new_limit}, conn_ref) do
      {:ok, new_state} ->
        {:noreply, new_state}

      {:error, _reason} ->
        {:noreply, state}
    end
  end

  # Handle StreamChannel high-level events
  @impl true
  def handle_info({:stream_lines, pid, stream, lines}, state) do
    cond do
      pid == state.backfill_channel ->
        streamed_lines = Enum.map(lines, fn line -> {stream, line} end)
        new_backfill_logs = Enum.reverse(streamed_lines) ++ state.backfill_logs
        {:noreply, %{state | backfill_logs: new_backfill_logs}}

      pid == state.stream_channel ->
        streamed_lines = Enum.map(lines, fn line -> {stream, line} end)
        new_pending_logs = Enum.reverse(streamed_lines) ++ state.pending_logs

        state =
          if is_nil(state.flush_timer) do
            timer_ref = Process.send_after(self(), :flush_logs, 100)
            %{state | pending_logs: new_pending_logs, flush_timer: timer_ref}
          else
            %{state | pending_logs: new_pending_logs}
          end

        {:noreply, state}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:stream_eof, pid}, state) do
    cond do
      pid == state.backfill_channel ->
        {:noreply, state}

      pid == state.stream_channel ->
        Logger.info("Received EOF from log stream for container #{state.container_id}")
        {:noreply, handle_disconnect(state, "EOF received")}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:stream_exit_status, pid, status}, state) do
    cond do
      pid == state.backfill_channel ->
        if status != 0 do
          Logger.info("Backfill command for #{state.container_id} exited with status #{status}")
          # Command failed, discard accumulated backfill error/logs
          {:noreply, %{state | backfill_logs: [], backfill_status: :failed}}
        else
          {:noreply, state}
        end

      pid == state.stream_channel ->
        Logger.info("Remote command for #{state.container_id} exited with status #{status}")
        {:noreply, handle_disconnect(state, "Command exited with status #{status}")}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:stream_closed, pid}, state) do
    cond do
      pid == state.backfill_channel ->
        state = finish_backfill(state)
        {:noreply, state}

      pid == state.stream_channel ->
        Logger.info("SSH Channel closed for container #{state.container_id}")
        {:noreply, handle_disconnect(state, "Channel closed")}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:backfill_timeout, state) do
    Logger.info("Backfill command for #{state.container_id} timed out")
    state = finish_backfill(state)
    {:noreply, state}
  end

  @impl true
  def handle_info(:flush_logs, state) do
    # Only reset flush_timer reference since timer has fired
    state = %{state | flush_timer: nil}
    state = flush_pending_logs(state)
    {:noreply, state}
  end

  @impl true
  def handle_info(:reconnect_stream, state) do
    state = %{state | reconnect_timer: nil}

    is_stopped =
      state.state in ["exited", "stopped", "dead", "paused"] or
        String.starts_with?(state.status, "Exited")

    can_stream? =
      state.should_stream and not is_stopped and
        ((is_pid(state.pool) and Process.alive?(state.pool)) or not is_nil(state.conn_ref))

    if can_stream? and is_nil(state.channel_id) do
      Logger.info("Attempting auto-reconnect log stream for #{state.container_id}...")

      case start_log_streaming(state, state.conn_ref) do
        {:ok, new_state} ->
          {:noreply, new_state}

        {:error, :pool_suspended} ->
          Logger.info(
            "Log stream reconnect paused for #{state.container_id}: connection pool suspended"
          )

          {:noreply, %{state | should_stream: false, reconnect_delay: 1000}}

        {:error, reason} ->
          delay = state.reconnect_delay
          next_delay = min(delay * 2, 15_000)

          Logger.warning(
            "Failed to auto-reconnect log stream for #{state.container_id}: #{inspect(reason)}. Retrying in #{delay}ms..."
          )

          timer = Process.send_after(self(), :reconnect_stream, delay)
          {:noreply, %{state | reconnect_timer: timer, reconnect_delay: next_delay}}
      end
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:EXIT, from, :normal}, state) do
    if from == state.backfill_channel do
      state = finish_backfill(state)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:EXIT, from, reason}, state) do
    cond do
      from == state.backfill_channel ->
        Logger.warning("Backfill channel process exited: #{inspect(reason)}")
        state = cancel_backfill(state)
        {:noreply, state}

      from == state.stream_channel ->
        Logger.warning("Stream channel process exited unexpectedly: #{inspect(reason)}")

        {:noreply,
         handle_disconnect(%{state | stream_channel: nil}, "Channel exited: #{inspect(reason)}")}

      true ->
        {:stop, reason, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    state = cancel_reconnect_timer(state)
    state = cancel_backfill(state)
    state = %{state | should_stream: false}

    # Force flush any pending logs on termination
    _ = flush_pending_logs(state)
    _ = close_log_channel(state)
    :ok
  end

  # Helpers

  defp do_start_streaming(state, conn_ref) do
    state = cancel_reconnect_timer(state)
    state = %{state | should_stream: true}

    is_stopped =
      state.state in ["exited", "stopped", "dead", "paused"] or
        String.starts_with?(state.status, "Exited")

    has_logs =
      if Process.whereis(Caudata.LogStore) do
        stats = Caudata.LogStore.get_stats(Caudata.LogStore, state.source_id)
        stats.size > 0
      else
        false
      end

    if is_stopped and (has_logs or state.stopped_logs_fetched) do
      {:ok, %{state | should_stream: false}}
    else
      already_streaming? =
        state.channel_id != nil and
          ((is_pid(state.pool) and Process.alive?(state.pool)) or state.conn_ref == conn_ref)

      if already_streaming? do
        {:ok, %{state | channel_opened_at: System.monotonic_time()}}
      else
        state = close_log_channel(state)
        state = %{state | should_stream: true}

        if is_nil(conn_ref) and not (is_pid(state.pool) and Process.alive?(state.pool)) do
          {{:error, :not_connected}, state}
        else
          case start_log_streaming(state, conn_ref) do
            {:ok, new_state} ->
              {:ok, %{new_state | reconnect_delay: 1000}}

            {:error, :pool_suspended} ->
              {{:error, :pool_suspended}, %{state | should_stream: false, reconnect_delay: 1000}}

            {:error, reason} ->
              if is_stopped do
                {{:error, reason}, %{state | should_stream: false, conn_ref: nil}}
              else
                timer = Process.send_after(self(), :reconnect_stream, 1000)

                {{:error, reason},
                 %{state | reconnect_timer: timer, conn_ref: conn_ref, reconnect_delay: 2000}}
              end
          end
        end
      end
    end
  end

  defp handle_disconnect(state, reason) do
    # Force flush any pending logs before disconnecting
    state = flush_pending_logs(state)

    Phoenix.PubSub.broadcast(
      Caudata.PubSub,
      "container_logs:#{state.profile_id}/#{state.container_id}",
      {:container_log_disconnected, state.profile_id, state.container_id, reason}
    )

    is_stopped =
      state.state in ["exited", "stopped", "dead", "paused"] or
        String.starts_with?(state.status, "Exited")

    if state.stream_channel do
      Caudata.SSH.StreamChannel.stop(state.stream_channel)
    end

    stable_duration_ms =
      if state.channel_opened_at do
        System.convert_time_unit(
          System.monotonic_time() - state.channel_opened_at,
          :native,
          :millisecond
        )
      else
        0
      end

    delay = if stable_duration_ms >= 10_000, do: 1000, else: state.reconnect_delay
    next_reconnect_delay = min(delay * 2, 15_000)

    state = %{
      state
      | stream_channel: nil,
        channel_id: nil,
        channel_opened_at: nil,
        reconnecting_stream: false,
        reconnect_delay: next_reconnect_delay
    }

    can_stream? =
      state.should_stream and not is_stopped and
        ((is_pid(state.pool) and Process.alive?(state.pool)) or not is_nil(state.conn_ref))

    if can_stream? do
      Logger.info("Scheduling log stream reconnect for #{state.container_id} in #{delay}ms")
      state = cancel_reconnect_timer(state)
      timer = Process.send_after(self(), :reconnect_stream, delay)
      %{state | reconnect_timer: timer}
    else
      %{
        state
        | conn_ref: nil,
          should_stream: false,
          stopped_logs_fetched: is_stopped || state.stopped_logs_fetched
      }
    end
  end

  defp start_log_streaming(state, conn_ref) do
    Logger.info("Streaming logs for #{state.container_id} on #{state.profile_id}...")

    stats =
      if Process.whereis(Caudata.LogStore) do
        Caudata.LogStore.get_stats(Caudata.LogStore, state.source_id)
      else
        %{size: 0, drop_count: 0, last_ts: nil}
      end

    log_cmd = build_log_command_for_container(state, stats)
    is_reconnect = stats.size > 0 and not is_nil(stats.last_ts) and stats.last_ts != ""

    state =
      if is_reconnect or stats.size > 0 do
        %{state | backfill_status: :done}
      else
        state
      end

    stream_opts = [
      cmd: log_cmd,
      notify_to: self(),
      ssh_client: state.ssh_client
    ]

    stream_opts =
      if is_pid(state.pool) and Process.alive?(state.pool) do
        Keyword.put(stream_opts, :pool, state.pool)
      else
        Keyword.put(stream_opts, :conn_ref, conn_ref)
      end

    case Caudata.SSH.StreamChannel.start_link(stream_opts) do
      {:ok, stream_pid} ->
        info = Caudata.SSH.StreamChannel.get_info(stream_pid)

        {:ok,
         %{
           state
           | stream_channel: stream_pid,
             conn_ref: info.conn_ref,
             channel_id: info.channel_id,
             channel_opened_at: System.monotonic_time(),
             reconnecting_stream: is_reconnect
         }}

      {:error, reason} ->
        Logger.info("Failed to open channel for container logs: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp build_log_command_for_container(state, stats) do
    cond do
      String.starts_with?(state.container_id, "file:") ->
        "file:" <> path = state.container_id
        quoted_path = Caudata.Shell.quote_arg(path)
        limit = if stats.size > 0, do: 0, else: state.tail_limit || 1000

        Caudata.Shell.wrap_supervised_sudo(
          "tail -n #{limit} -F #{quoted_path}",
          state.password
        )

      String.starts_with?(state.container_id, "systemd:") ->
        "systemd:" <> service_name = state.container_id
        quoted_service = Caudata.Shell.quote_arg(service_name)

        cmd =
          cond do
            stats.size > 0 && stats.last_ts && stats.last_ts != "" ->
              limit = state.tail_limit || 1000

              since_ts =
                stats.last_ts
                |> clamp_timestamp_max_age(3600)
                |> format_systemd_timestamp()
                |> Caudata.Shell.quote_arg()

              "journalctl -u #{quoted_service} -f -n #{limit} --since #{since_ts}"

            stats.size > 0 ->
              "journalctl -u #{quoted_service} -f -n 0"

            true ->
              limit = state.tail_limit || 1000
              "journalctl -u #{quoted_service} -f -n #{limit}"
          end

        Caudata.Shell.wrap_supervised_sudo(cmd, state.password)

      String.starts_with?(state.container_id, "launchd:") ->
        "launchd:" <> service_name = state.container_id

        escaped_predicate_val =
          service_name
          |> String.replace("\\", "\\\\")
          |> String.replace("\"", "\\\"")

        quoted_predicate = Caudata.Shell.quote_arg("process == \"#{escaped_predicate_val}\"")

        Caudata.Shell.wrap_supervised_sudo(
          "log stream --predicate #{quoted_predicate}",
          state.password
        )

      true ->
        quoted_container_id = Caudata.Shell.quote_arg(state.container_id)

        cmd =
          cond do
            stats.size > 0 && stats.last_ts && stats.last_ts != "" ->
              limit = state.tail_limit || 1000

              since_ts =
                stats.last_ts
                |> clamp_timestamp_max_age(3600)
                |> Caudata.Shell.quote_arg()

              "docker logs -t --follow --tail #{limit} --since #{since_ts} #{quoted_container_id}"

            stats.size > 0 ->
              "docker logs -t --follow --tail 0 #{quoted_container_id}"

            true ->
              limit = state.tail_limit || 1000
              "docker logs -t --follow --tail #{limit} #{quoted_container_id}"
          end

        Caudata.Shell.wrap_supervised_sudo(cmd, state.password)
    end
  end

  defp close_log_channel(state) do
    # Cancel any active reconnect timer or flush timer and flush logs before closing the channel
    state = cancel_reconnect_timer(state)
    state = cancel_flush_timer(state)
    state = flush_pending_logs(state)
    state = cancel_backfill(state)

    if state.stream_channel do
      Caudata.SSH.StreamChannel.stop(state.stream_channel)
    end

    %{
      state
      | stream_channel: nil,
        channel_id: nil,
        conn_ref: nil,
        channel_opened_at: nil,
        reconnecting_stream: false,
        reconnect_timer: nil,
        backfill_status: :idle
    }
  end

  # Cancels the active reconnect timer if it exists and flushes any message from the mailbox
  defp cancel_reconnect_timer(state) do
    if state.reconnect_timer do
      Process.cancel_timer(state.reconnect_timer)

      receive do
        :reconnect_stream -> :ok
      after
        0 -> :ok
      end

      %{state | reconnect_timer: nil}
    else
      state
    end
  end

  # Flush logs helper that writes all pending logs to LogStore
  defp flush_pending_logs(state) do
    if state.pending_logs != [] do
      logs_to_send = state.pending_logs |> Enum.reverse() |> prepare_log_entries()

      state =
        if state.reconnecting_stream do
          limit = state.tail_limit || 1000

          if length(logs_to_send) >= limit do
            Logger.info(
              "Log limit reached on reconnect (#{length(logs_to_send)} lines >= #{limit}). Clearing old log buffer for continuous history."
            )

            LogStore.clear_logs(state.source_id)
          end

          %{state | reconnecting_stream: false}
        else
          state
        end

      LogStore.append_prepared_logs(state.source_id, logs_to_send)
      state = %{state | pending_logs: []}

      maybe_trigger_backfill(state, logs_to_send)
    else
      state
    end
  end

  defp maybe_trigger_backfill(state, logs) do
    backfill_limit = max(0, state.target_capacity - (state.tail_limit || 1000))

    if state.backfill_status == :idle and state.should_stream and backfill_limit > 0 do
      case find_first_timestamp(logs) do
        nil ->
          %{state | backfill_status: :done}

        first_ts ->
          case build_backfill_command_for_container(state, first_ts, backfill_limit) do
            nil ->
              %{state | backfill_status: :done, first_ts: first_ts}

            backfill_cmd ->
              start_backfill_stream(state, backfill_cmd, first_ts)
          end
      end
    else
      state
    end
  end

  defp start_backfill_stream(state, backfill_cmd, first_ts) do
    backfill_opts = [
      cmd: backfill_cmd,
      notify_to: self(),
      ssh_client: state.ssh_client
    ]

    backfill_opts =
      if is_pid(state.pool) and Process.alive?(state.pool) do
        Keyword.put(backfill_opts, :pool, state.pool)
      else
        Keyword.put(backfill_opts, :conn_ref, state.conn_ref)
      end

    case Caudata.SSH.StreamChannel.start_link(backfill_opts) do
      {:ok, pid} ->
        timer = Process.send_after(self(), :backfill_timeout, 15_000)

        %{
          state
          | backfill_channel: pid,
            backfill_status: :running,
            backfill_timer: timer,
            backfill_logs: [],
            first_ts: first_ts
        }

      {:error, reason} ->
        Logger.warning(
          "Backfill stream failed to start for #{state.container_id}: #{inspect(reason)}"
        )

        %{state | backfill_status: :failed, first_ts: first_ts}
    end
  end

  defp finish_backfill(state) do
    state = cancel_backfill_timer(state)

    if state.backfill_channel do
      Caudata.SSH.StreamChannel.stop(state.backfill_channel)
    end

    if state.backfill_status != :failed and state.backfill_logs != [] do
      ordered_logs = state.backfill_logs |> Enum.reverse() |> prepare_log_entries()
      Caudata.LogStore.prepend_prepared_logs(state.source_id, ordered_logs)
    end

    final_status = if state.backfill_status == :failed, do: :failed, else: :done
    %{state | backfill_channel: nil, backfill_logs: [], backfill_status: final_status}
  end

  defp prepare_log_entries(lines) do
    Enum.map(lines, fn
      %{timestamp: ts, stream: stream, message: msg} ->
        %{timestamp: ts, stream: stream, message: Caudata.LogSanitizer.sanitize(msg)}

      {stream, line} when is_binary(line) ->
        {ts, msg} = Caudata.Native.parse_docker_log(line)
        %{timestamp: ts, stream: stream, message: Caudata.LogSanitizer.sanitize(msg)}

      line when is_binary(line) ->
        {ts, msg} = Caudata.Native.parse_docker_log(line)
        %{timestamp: ts, stream: :stdout, message: Caudata.LogSanitizer.sanitize(msg)}
    end)
  end

  defp cancel_backfill(state) do
    state = cancel_backfill_timer(state)

    if state.backfill_channel do
      Caudata.SSH.StreamChannel.stop(state.backfill_channel)
    end

    %{state | backfill_channel: nil, backfill_logs: [], backfill_status: :failed}
  end

  defp cancel_backfill_timer(state) do
    if state.backfill_timer do
      Process.cancel_timer(state.backfill_timer)

      receive do
        :backfill_timeout -> :ok
      after
        0 -> :ok
      end

      %{state | backfill_timer: nil}
    else
      state
    end
  end

  defp find_first_timestamp(logs) do
    Enum.find_value(logs, fn
      {_stream, line} when is_binary(line) ->
        case Caudata.Native.parse_docker_log(line) do
          {ts, _msg} when is_binary(ts) and ts != "" -> ts
          _ -> nil
        end

      %{timestamp: ts} when is_binary(ts) and ts != "" ->
        ts

      line when is_binary(line) ->
        case Caudata.Native.parse_docker_log(line) do
          {ts, _msg} when is_binary(ts) and ts != "" -> ts
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp build_backfill_command_for_container(state, first_ts, limit) do
    cond do
      String.starts_with?(state.container_id, "file:") ->
        nil

      String.starts_with?(state.container_id, "systemd:") ->
        "systemd:" <> service_name = state.container_id
        quoted_service = Caudata.Shell.quote_arg(service_name)
        quoted_until = first_ts |> format_systemd_timestamp() |> Caudata.Shell.quote_arg()
        cmd = "journalctl -u #{quoted_service} -n #{limit} --until #{quoted_until}"
        Caudata.Shell.wrap_supervised_sudo(cmd, state.password)

      String.starts_with?(state.container_id, "launchd:") ->
        nil

      true ->
        quoted_container_id = Caudata.Shell.quote_arg(state.container_id)
        quoted_until = Caudata.Shell.quote_arg(first_ts)
        cmd = "docker logs -t --tail #{limit} --until #{quoted_until} #{quoted_container_id}"
        Caudata.Shell.wrap_supervised_sudo(cmd, state.password)
    end
  end

  # Cancels the active flush timer if it exists and flushes any message from the mailbox
  defp cancel_flush_timer(state) do
    if state.flush_timer do
      Process.cancel_timer(state.flush_timer)

      # Drain any pending :flush_logs message from mailbox
      receive do
        :flush_logs -> :ok
      after
        0 -> :ok
      end

      %{state | flush_timer: nil}
    else
      state
    end
  end

  def clamp_timestamp_max_age(nil, _max_seconds), do: nil
  def clamp_timestamp_max_age("", _max_seconds), do: nil

  def clamp_timestamp_max_age(last_ts, max_seconds)
      when is_binary(last_ts) and is_integer(max_seconds) do
    case parse_iso8601_dt(last_ts) do
      {:ok, dt} ->
        now = DateTime.utc_now()
        min_allowed = DateTime.add(now, -max_seconds, :second)

        if DateTime.compare(dt, min_allowed) == :lt do
          DateTime.to_iso8601(min_allowed)
        else
          last_ts
        end

      _ ->
        last_ts
    end
  end

  def format_systemd_timestamp(nil), do: nil
  def format_systemd_timestamp(""), do: nil

  def format_systemd_timestamp(ts) when is_binary(ts) do
    case parse_iso8601_dt(ts) do
      {:ok, dt} -> Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")
      _ -> ts
    end
  end

  defp parse_iso8601_dt(last_ts) do
    case DateTime.from_iso8601(last_ts) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      _ ->
        case NaiveDateTime.from_iso8601(last_ts) do
          {:ok, ndt} -> {:ok, DateTime.from_naive!(ndt, "Etc/UTC")}
          _ -> :error
        end
    end
  end
end
