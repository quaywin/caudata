defmodule Caudata.ServerWorker do
  use GenServer, restart: :temporary
  require Logger
  alias Caudata.LogSanitizer

  @max_reconnect_delay 10_000
  @initial_reconnect_delay 1000
  @initial_auth_reconnect_delay 2000
  @max_auth_failures 5
  @max_active_streams 5
  @health_check_interval 15_000
  @idle_health_check_interval 30_000
  @heartbeat_interval 15_000
  @idle_pause_delay 60_000
  @activity_timeout 15_000
  @discovery_timeout 15_000
  @initial_events_reconnect_delay 2_000
  @max_events_reconnect_delay 30_000
  @default_event_refresh_debounce_delay 250
  @default_refresh_retry_delay 500
  @max_refresh_retries 3

  @docker_discovery_cmd "echo '===DOCKER==='; docker ps -a --no-trunc --format '{{json .}}' 2>/dev/null"
  @os_discovery_cmd "echo '===OS==='; uname -s"
  @systemd_discovery_cmd "echo '===SYSTEMD==='; if command -v systemctl >/dev/null 2>&1; then systemctl list-units --type=service --no-legend --no-pager 2>/dev/null; fi"
  @launchd_discovery_cmd "echo '===LAUNCHD==='; if command -v launchctl >/dev/null 2>&1; then launchctl list 2>/dev/null; for dir in '/System/Library/LaunchDaemons' '/Library/LaunchDaemons' '/Library/LaunchAgents' \"$HOME/Library/LaunchAgents\"; do if [ -d \"$dir\" ]; then find \"$dir\" -name '*.plist' -maxdepth 1 2>/dev/null | while read -r plist; do label=$(basename \"$plist\" .plist); echo \"- 0 $label\"; done; fi; done; fi"

  @discovery_cmd Enum.join(
                   [
                     @docker_discovery_cmd,
                     @os_discovery_cmd,
                     @systemd_discovery_cmd,
                     @launchd_discovery_cmd
                   ],
                   "; "
                 )

  defstruct [
    :profile,
    :status,
    :conn_ref,
    :conn_monitor_ref,
    :reconnect_delay,
    :reconnect_timer,
    :ssh_client,
    :containers,
    :container_pids,
    :list_channel_id,
    :list_buffer,
    :active_container_id,
    :active_container_name,
    active_container_service_key: nil,
    events_channel_id: nil,
    enable_events: nil,
    metrics_channel_id: nil,
    enable_metrics: nil,
    metrics: nil,
    metrics_buffer: "",
    events_buffer: "",
    events_reconnect_timer: nil,
    events_reconnect_delay: @initial_events_reconnect_delay,
    initial_events_reconnect_delay: @initial_events_reconnect_delay,
    events_opened_at: nil,
    events_last_exit_status: nil,
    metrics_reconnect_timer: nil,
    metrics_reconnect_delay: @initial_events_reconnect_delay,
    initial_metrics_reconnect_delay: @initial_events_reconnect_delay,
    metrics_opened_at: nil,
    container_stats_reconnect_timer: nil,
    container_stats_reconnect_delay: @initial_events_reconnect_delay,
    initial_container_stats_reconnect_delay: @initial_events_reconnect_delay,
    container_stats_opened_at: nil,
    container_stats_last_exit_status: nil,
    batch_stats_unsupported: false,
    event_refresh_timer: nil,
    event_refresh_debounce_delay: @default_event_refresh_debounce_delay,
    refresh_retry_count: 0,
    refresh_retry_delay: @default_refresh_retry_delay,
    validation_channels: %{},
    health_check_timer: nil,
    heartbeat_timer: nil,
    last_activity_at: nil,
    container_stats_channel_id: nil,
    container_stats_timer: nil,
    container_stats_buffer: "",
    container_stats_mode: nil,
    container_ctm_samples: %{},
    container_ctm_env: nil,
    log_stream_timer: nil,
    log_debounce_delay: 100,
    stats_debounce_delay: 300,
    containers_dirty: false,
    broadcast_timer: nil,
    pool: nil,
    owns_pool: false,
    pool_max_channels: nil,
    max_active_streams: nil,
    container_net_samples: %{},
    container_monitors: %{},
    share_primary_conn: true,
    discovery_timer: nil,
    conn_task_ref: nil,
    conn_task_monitor_ref: nil,
    auth_failures: 0,
    is_active: true,
    telemetry_paused: false,
    idle_timer: nil
  ]

  # Client API

  def start_link({profile, opts}) do
    GenServer.start_link(__MODULE__, {profile, opts},
      name: {:via, Registry, {Caudata.ServerRegistry, profile.id}}
    )
  end

  @doc """
  Marks whether this server is currently focused by the UI.
  Inactive servers keep their SSH connection and `docker events` listener open,
  but pause host metrics, batch container stats, and background log streams after
  #{div(@idle_pause_delay, 1000)}s idle.
  """
  def set_active(pid, active?) when is_boolean(active?) do
    GenServer.cast(pid, {:set_active, active?})
  end

  @doc """
  Clears the currently tracked active container (e.g., when explicitly removed and no
  replacement container is selected).
  """
  def clear_active_container(pid) do
    GenServer.cast(pid, :clear_active_container)
  end

  @doc """
  Gets the status of the server worker.
  """
  def get_status(pid) do
    try do
      GenServer.call(pid, :get_status, 100)
    catch
      :exit, _ -> :disconnected
    end
  end

  @doc """
  Gets the list of discovered containers.
  """
  def get_containers(pid) do
    try do
      GenServer.call(pid, :get_containers, 100)
    catch
      :exit, _ -> []
    end
  end

  @doc """
  Gets the current metrics of the server.
  """
  def get_metrics(pid) do
    try do
      GenServer.call(pid, :get_metrics, 100)
    catch
      :exit, _ -> nil
    end
  end

  @doc """
  Executes a Docker action on a container (e.g. :start, :stop, :restart, :kill, :remove, :inspect).
  """
  def exec_container_action(pid, action, container_id) do
    try do
      GenServer.call(pid, {:exec_container_action, action, container_id}, 30_000)
    catch
      :exit, reason -> {:error, {:exit, reason}}
    end
  end

  # GenServer Callbacks

  @impl true
  def init({profile, opts}) do
    # Trap exit to ensure terminate/2 is called on supervisor shutdown
    Process.flag(:trap_exit, true)

    ssh_client =
      cond do
        Map.get(profile, :is_local, false) ->
          Caudata.LocalClient

        true ->
          Keyword.get(opts, :ssh_client) ||
            Application.get_env(:caudata, :ssh_client, Caudata.SSHClient.Native)
      end

    log_delay =
      Keyword.get(opts, :log_debounce_delay) ||
        Application.get_env(:caudata, :log_debounce_delay, 100)

    stats_delay =
      Keyword.get(opts, :stats_debounce_delay) ||
        Application.get_env(:caudata, :stats_debounce_delay, 300)

    event_refresh_delay =
      Keyword.get(opts, :event_refresh_debounce_delay) ||
        Application.get_env(
          :caudata,
          :event_refresh_debounce_delay,
          @default_event_refresh_debounce_delay
        )

    events_reconnect_delay =
      Keyword.get(opts, :events_reconnect_delay, @initial_events_reconnect_delay)

    metrics_reconnect_delay =
      Keyword.get(opts, :metrics_reconnect_delay, @initial_events_reconnect_delay)

    container_stats_reconnect_delay =
      Keyword.get(opts, :container_stats_reconnect_delay, @initial_events_reconnect_delay)

    refresh_retry_delay = Keyword.get(opts, :refresh_retry_delay, @default_refresh_retry_delay)

    share_primary_conn = Keyword.get(opts, :share_primary_conn, true)
    # Reserve headroom on the shared primary connection for ServerWorker's
    # discovery, events, metrics, stats, and transient action/health channels.
    default_max_ch = if share_primary_conn, do: 4, else: 8
    pool_max_channels = Keyword.get(opts, :max_channels_per_conn, default_max_ch)

    {pool, owns_pool} =
      cond do
        pid = Keyword.get(opts, :pool) ->
          if is_pid(pid), do: {pid, false}, else: {nil, false}

        Keyword.get(opts, :use_pool, Application.get_env(:caudata, :env) != :test) ->
          {start_owned_pool(profile, ssh_client, pool_max_channels), true}

        true ->
          {nil, false}
      end

    max_streams = Keyword.get(opts, :max_active_streams, @max_active_streams)

    state = %__MODULE__{
      profile: profile,
      status: :connecting,
      conn_ref: nil,
      conn_monitor_ref: nil,
      reconnect_delay: @initial_reconnect_delay,
      reconnect_timer: nil,
      ssh_client: ssh_client,
      pool: pool,
      owns_pool: owns_pool,
      pool_max_channels: pool_max_channels,
      share_primary_conn: share_primary_conn,
      max_active_streams: max_streams,
      containers: [],
      container_pids: %{},
      list_channel_id: nil,
      list_buffer: "",
      active_container_id: nil,
      active_container_name: nil,
      active_container_service_key: nil,
      events_channel_id: nil,
      enable_events:
        Keyword.get(opts, :enable_events, Application.get_env(:caudata, :env) != :test),
      events_buffer: "",
      events_reconnect_timer: nil,
      events_reconnect_delay: events_reconnect_delay,
      initial_events_reconnect_delay: events_reconnect_delay,
      events_opened_at: nil,
      events_last_exit_status: nil,
      metrics_reconnect_timer: nil,
      metrics_reconnect_delay: metrics_reconnect_delay,
      initial_metrics_reconnect_delay: metrics_reconnect_delay,
      metrics_opened_at: nil,
      container_stats_reconnect_timer: nil,
      container_stats_reconnect_delay: container_stats_reconnect_delay,
      initial_container_stats_reconnect_delay: container_stats_reconnect_delay,
      container_stats_opened_at: nil,
      container_stats_last_exit_status: nil,
      batch_stats_unsupported: false,
      event_refresh_timer: nil,
      event_refresh_debounce_delay: event_refresh_delay,
      refresh_retry_count: 0,
      refresh_retry_delay: refresh_retry_delay,
      validation_channels: %{},
      metrics_channel_id: nil,
      metrics_buffer: "",
      enable_metrics:
        Keyword.get(opts, :enable_metrics, Application.get_env(:caudata, :env) != :test),
      metrics: nil,
      container_stats_channel_id: nil,
      container_stats_timer: nil,
      container_stats_buffer: "",
      log_stream_timer: nil,
      log_debounce_delay: log_delay,
      stats_debounce_delay: stats_delay,
      discovery_timer: nil,
      conn_task_ref: nil,
      conn_task_monitor_ref: nil
    }

    # Broadcast initial connecting status
    broadcast_status(profile.id, :connecting)

    # Trigger async connect
    send(self(), :connect)

    {:ok, state}
  end

  @impl true
  def handle_call(:get_status, _from, state) do
    {:reply, state.status, state}
  end

  @impl true
  def handle_call(:get_containers, _from, state) do
    {:reply, state.containers, state}
  end

  @impl true
  def handle_call(:get_metrics, _from, state) do
    {:reply, state.metrics, state}
  end

  @impl true
  def handle_call({:validate_path, path}, from, state) do
    if is_nil(state.conn_ref) do
      {:reply, {:error, :not_connected}, state}
    else
      case state.ssh_client.open_channel(state.conn_ref) do
        {:ok, channel_id} ->
          quoted_path = Caudata.Shell.quote_arg(path)
          cmd = "if [ -r #{quoted_path} ]; then echo valid; else echo invalid; fi"
          wrapped_cmd = Caudata.Shell.wrap_sudo(cmd, state.profile.password)

          case state.ssh_client.exec(state.conn_ref, channel_id, wrapped_cmd) do
            :ok ->
              new_validations = Map.put(state.validation_channels, channel_id, {from, ""})
              {:noreply, %{state | validation_channels: new_validations}}

            {:error, reason} ->
              state.ssh_client.close_channel(state.conn_ref, channel_id)
              {:reply, {:error, reason}, state}
          end

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    end
  end

  @impl true
  def handle_call({:exec_container_action, action, container_id}, from, state) do
    if is_nil(state.conn_ref) do
      {:reply, {:error, :not_connected}, state}
    else
      case state.ssh_client.open_channel(state.conn_ref) do
        {:ok, channel_id} ->
          quoted_id = Caudata.Shell.quote_arg(container_id)

          cmd =
            case action do
              :start -> "docker start #{quoted_id}"
              :stop -> "docker stop #{quoted_id}"
              :restart -> "docker restart #{quoted_id}"
              :kill -> "docker kill #{quoted_id}"
              :remove -> "docker rm #{quoted_id}"
              :inspect -> "docker inspect #{quoted_id}"
              _ -> nil
            end

          if cmd do
            wrapped_cmd = Caudata.Shell.wrap_sudo(cmd, state.profile.password)

            case state.ssh_client.exec(state.conn_ref, channel_id, wrapped_cmd) do
              :ok ->
                new_validations =
                  Map.put(state.validation_channels, channel_id, {from, action, ""})

                {:noreply, %{state | validation_channels: new_validations}}

              {:error, reason} ->
                state.ssh_client.close_channel(state.conn_ref, channel_id)
                {:reply, {:error, reason}, state}
            end
          else
            state.ssh_client.close_channel(state.conn_ref, channel_id)
            {:reply, {:error, :invalid_action}, state}
          end

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    end
  end

  @impl true
  def handle_call({:stream_container_logs, container_id}, _from, state) do
    container_id = to_string(container_id)

    {active_container_name, active_container_service_key} =
      case Enum.find(state.containers, &(to_string(&1.id) == container_id)) do
        nil ->
          if state.active_container_id == container_id do
            {state.active_container_name, state.active_container_service_key}
          else
            {nil, nil}
          end

        c ->
          {to_string(c.name), Map.get(c, :service_key)}
      end

    new_state =
      %{
        state
        | active_container_id: container_id,
          active_container_name: active_container_name,
          active_container_service_key: active_container_service_key,
          is_active: true
      }
      |> cancel_idle_timer()
      |> cancel_log_stream_timer()

    new_state =
      if new_state.telemetry_paused and new_state.status == :connected and
           not is_nil(new_state.conn_ref) do
        case start_metrics_streaming(%{new_state | telemetry_paused: false}) do
          {:ok, resumed_state} ->
            schedule_health_check(resumed_state)

          {:disconnect, disconnected_state, reason} ->
            {:noreply, next} = handle_disconnect(disconnected_state, reason)
            next
        end
      else
        %{new_state | telemetry_paused: false}
      end

    new_state =
      if new_state.conn_ref do
        case maybe_update_container_stats_stream(new_state) do
          {:ok, next_state} ->
            next_state

          {:disconnect, next_state, reason} ->
            {:noreply, disconnected_state} = handle_disconnect(next_state, reason)
            disconnected_state
        end
      else
        new_state
      end

    if new_state.log_debounce_delay == 0 do
      new_state = do_start_log_streaming(new_state)
      {:reply, :ok, new_state}
    else
      timer = Process.send_after(self(), :start_log_streaming, new_state.log_debounce_delay)
      new_state = %{new_state | log_stream_timer: timer}
      {:reply, :ok, new_state}
    end
  end

  @impl true
  def handle_cast({:set_active, true}, state) do
    state = cancel_idle_timer(%{state | is_active: true})

    if state.telemetry_paused and state.status == :connected and not is_nil(state.conn_ref) do
      resume_from_idle(%{state | telemetry_paused: false})
    else
      {:noreply, %{state | telemetry_paused: false}}
    end
  end

  def handle_cast({:set_active, false}, state) do
    state = %{state | is_active: false}

    cond do
      state.telemetry_paused ->
        {:noreply, state}

      state.status == :connected and not is_nil(state.conn_ref) and is_nil(state.idle_timer) ->
        timer = Process.send_after(self(), :enter_idle, @idle_pause_delay)
        {:noreply, %{state | idle_timer: timer}}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:update_profile, updated_profile}, state) do
    old_profile = state.profile
    new_state = %{state | profile: updated_profile}

    safe_pool_call(new_state.pool, :update_profile, fn ->
      Caudata.SSH.ConnectionPool.update_profile(new_state.pool, updated_profile)
    end)

    credentials_changed =
      old_profile.host_name != updated_profile.host_name or
        old_profile.port != updated_profile.port or
        old_profile.user != updated_profile.user or
        old_profile.identity_file != updated_profile.identity_file or
        Map.get(old_profile, :password) != Map.get(updated_profile, :password) or
        Map.get(old_profile, :auth_method) != Map.get(updated_profile, :auth_method) or
        Map.get(old_profile, :ssh_agent_socket) != Map.get(updated_profile, :ssh_agent_socket)

    custom_logs_changed = old_profile.custom_logs != updated_profile.custom_logs

    services_changed =
      MapSet.new(Enum.map(Map.get(old_profile, :enabled_services) || [], &to_string/1)) !=
        MapSet.new(Enum.map(Map.get(updated_profile, :enabled_services) || [], &to_string/1))

    cond do
      credentials_changed ->
        if new_state.conn_ref do
          handle_disconnect(new_state, "Profile credentials updated")
        else
          new_state = cancel_reconnect_timer(new_state)

          safe_pool_call(new_state.pool, :close_all, fn ->
            Caudata.SSH.ConnectionPool.close_all(new_state.pool)
          end)

          broadcast_status(new_state.profile.id, :connecting)
          send(self(), :connect)

          {:noreply,
           %{
             new_state
             | status: :connecting,
               auth_failures: 0,
               reconnect_delay: @initial_reconnect_delay
           }}
        end

      (custom_logs_changed or services_changed) and new_state.conn_ref ->
        if custom_logs_changed do
          GenServer.cast(self(), :refresh_containers)
        end

        if services_changed do
          restarted_state =
            %{new_state | batch_stats_unsupported: false}
            |> close_container_stats_channel()

          if restarted_state.telemetry_paused do
            {:noreply, restarted_state}
          else
            case start_container_stats_streaming!(restarted_state) do
              {:ok, started_state} -> {:noreply, started_state}
              {:disconnect, disc_state, reason} -> handle_disconnect(disc_state, reason)
            end
          end
        else
          {:noreply, new_state}
        end

      true ->
        {:noreply, new_state}
    end
  end

  @impl true
  def handle_cast(:clear_active_container, state) do
    {:noreply,
     %{
       state
       | active_container_id: nil,
         active_container_name: nil,
         active_container_service_key: nil
     }}
  end

  @impl true
  def handle_cast(:refresh_containers, state) do
    do_refresh_containers(%{state | refresh_retry_count: 0})
  end

  defp do_refresh_containers(state) do
    state = cancel_event_refresh_timer(state)

    if state.conn_ref do
      state = close_list_channel(state)

      Logger.info("Refreshing containers list for #{state.profile.id}...")

      case state.ssh_client.open_channel(state.conn_ref) do
        {:ok, list_channel_id} ->
          wrapped_cmd = Caudata.Shell.wrap_supervised_sudo(@discovery_cmd, state.profile.password)

          case state.ssh_client.exec(
                 state.conn_ref,
                 list_channel_id,
                 wrapped_cmd
               ) do
            :ok ->
              state =
                state
                |> schedule_discovery_timeout()
                |> schedule_heartbeat()

              {:noreply,
               %{
                 state
                 | list_channel_id: list_channel_id,
                   list_buffer: "",
                   refresh_retry_count: 0
               }}

            {:error, reason} ->
              Logger.warning("Failed to exec docker ps on refresh: #{inspect(reason)}")
              state.ssh_client.close_channel(state.conn_ref, list_channel_id)
              handle_refresh_error(state, reason, "Failed to exec discovery on refresh")
          end

        {:error, reason} ->
          Logger.warning("Failed to open channel on refresh: #{inspect(reason)}")
          handle_refresh_error(state, reason, "Failed to open channel on refresh")
      end
    else
      if is_nil(state.conn_task_ref) do
        state = cancel_reconnect_timer(state)
        broadcast_status(state.profile.id, :connecting)
        send(self(), :connect)

        {:noreply,
         %{
           state
           | status: :connecting,
             auth_failures: 0,
             reconnect_delay: @initial_reconnect_delay
         }}
      else
        {:noreply, state}
      end
    end
  end

  defp handle_refresh_error(state, reason, context) do
    if Caudata.SSHClient.connection_fatal_error?(reason) do
      handle_disconnect(state, "#{context}: #{inspect(reason)}")
    else
      if state.refresh_retry_count < @max_refresh_retries do
        delay = state.refresh_retry_delay * Integer.pow(2, state.refresh_retry_count)

        Logger.warning(
          "#{context} on #{state.profile.id} (non-fatal: #{inspect(reason)}); retrying refresh in #{delay}ms"
        )

        state = %{state | refresh_retry_count: state.refresh_retry_count + 1}
        {:noreply, schedule_event_refresh(state, delay)}
      else
        Logger.warning(
          "#{context} on #{state.profile.id} (non-fatal: #{inspect(reason)}); max retries reached, keeping SSH connection open"
        )

        {:noreply, %{state | refresh_retry_count: 0}}
      end
    end
  end

  @impl true
  def handle_info(:connect, state) do
    state =
      state
      |> cancel_reconnect_timer()
      |> clear_conn_task()

    Logger.info(
      "Connecting to server #{state.profile.id} (#{state.profile.host_name}:#{state.profile.port})"
    )

    parent = self()
    connect_opts = Caudata.Profile.to_connect_opts(state.profile)

    ssh_client = state.ssh_client
    host = state.profile.host_name
    port = state.profile.port
    task_ref = make_ref()

    {:ok, task_pid} =
      Task.start(fn ->
        try do
          case ssh_client.connect(host, port, connect_opts) do
            {:ok, conn_ref} ->
              send(parent, {:ssh_connected, task_ref, conn_ref})

            {:error, reason} ->
              send(parent, {:ssh_connect_failed, task_ref, reason})
          end
        catch
          kind, reason ->
            send(parent, {:ssh_connect_failed, task_ref, {kind, reason}})
        end
      end)

    task_monitor_ref = Process.monitor(task_pid)

    {:noreply, %{state | conn_task_ref: task_ref, conn_task_monitor_ref: task_monitor_ref}}
  end

  @impl true
  def handle_info({:ssh_connect_failed, task_ref, reason}, state) do
    if state.conn_task_ref == task_ref and is_nil(state.conn_ref) do
      Logger.info("Failed to establish SSH connection to #{state.profile.id}: #{inspect(reason)}")
      handle_connect_failure(clear_conn_task(state), reason)
    else
      Logger.debug("Ignoring stale ssh_connect_failed for #{state.profile.id}")
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    cond do
      state.conn_monitor_ref && ref == state.conn_monitor_ref ->
        Logger.warning("SSH connection lost for #{state.profile.id}: #{inspect(reason)}")
        handle_disconnect(state, "SSH connection lost: #{inspect(reason)}")

      state.conn_task_monitor_ref && ref == state.conn_task_monitor_ref ->
        state = %{state | conn_task_ref: nil, conn_task_monitor_ref: nil}

        if is_nil(state.conn_ref) and reason != :normal do
          Logger.warning("SSH connect task exited for #{state.profile.id}: #{inspect(reason)}")
          handle_connect_failure(state, {:task_exit, reason})
        else
          {:noreply, state}
        end

      Map.has_key?(state.container_monitors, ref) ->
        {container_id, remaining_monitors} = Map.pop(state.container_monitors, ref)

        Logger.warning(
          "ContainerWorker #{container_id} on #{state.profile.id} exited: #{inspect(reason)}"
        )

        {:noreply,
         %{
           state
           | container_monitors: remaining_monitors,
             container_pids: Map.delete(state.container_pids, container_id)
         }}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:ssh_connected, task_ref, conn_ref}, state) do
    if state.conn_task_ref == task_ref and state.status == :connecting and is_nil(state.conn_ref) do
      handle_ssh_connected(conn_ref, clear_conn_task(state))
    else
      Logger.debug("Discarding stale ssh_connected for #{state.profile.id}")
      state.ssh_client.close(conn_ref)
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:discovery_timeout, state) do
    state = %{state | discovery_timer: nil}

    if state.list_channel_id do
      Logger.warning("Discovery timed out on #{state.profile.id}, treating as disconnected")
      state = close_list_channel(state)
      handle_disconnect(state, "Container discovery timed out")
    else
      {:noreply, state}
    end
  end

  # Handle SSH incoming messages
  @impl true
  def handle_info(
        {:ssh_cm, conn_ref, {:data, channel_id, _stream_id, chunk}},
        state
      ) do
    if conn_ref == state.conn_ref do
      _ = state.ssh_client.adjust_window(conn_ref, channel_id, byte_size(to_string(chunk)))
    end

    now = System.system_time(:millisecond)

    cond do
      conn_ref == state.conn_ref && Map.has_key?(state.validation_channels, channel_id) ->
        val_entry = Map.get(state.validation_channels, channel_id)

        new_val_entry =
          case val_entry do
            {from, buffer} -> {from, buffer <> to_string(chunk)}
            {from, action, buffer} -> {from, action, buffer <> to_string(chunk)}
          end

        new_validations = Map.put(state.validation_channels, channel_id, new_val_entry)
        {:noreply, %{state | validation_channels: new_validations, last_activity_at: now}}

      conn_ref == state.conn_ref && channel_id == state.list_channel_id ->
        new_buffer = state.list_buffer <> to_string(chunk)
        {:noreply, %{state | list_buffer: new_buffer, last_activity_at: now}}

      conn_ref == state.conn_ref && channel_id == state.events_channel_id ->
        chunk_str = to_string(chunk)
        {lines, new_events_buffer} = LogSanitizer.process_chunk(chunk_str, state.events_buffer)
        state = Enum.reduce(lines, state, &handle_docker_event/2)
        {:noreply, %{state | events_buffer: new_events_buffer, last_activity_at: now}}

      conn_ref == state.conn_ref && channel_id == state.metrics_channel_id ->
        chunk_str = to_string(chunk)
        {lines, new_metrics_buffer} = LogSanitizer.process_chunk(chunk_str, state.metrics_buffer)
        state = Enum.reduce(lines, state, &handle_metrics_line/2)
        {:noreply, %{state | metrics_buffer: new_metrics_buffer, last_activity_at: now}}

      conn_ref == state.conn_ref && channel_id == state.container_stats_channel_id ->
        chunk_str = to_string(chunk)

        {lines, new_stats_buffer} =
          LogSanitizer.process_chunk(chunk_str, state.container_stats_buffer)

        state = Enum.reduce(lines, state, &handle_metrics_line/2)
        {:noreply, %{state | container_stats_buffer: new_stats_buffer, last_activity_at: now}}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(
        {:ssh_cm, conn_ref, {:eof, channel_id}},
        state
      ) do
    cond do
      conn_ref == state.conn_ref && channel_id == state.list_channel_id ->
        {:noreply, state}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(
        {:ssh_cm, conn_ref, {:exit_status, channel_id, status}},
        state
      ) do
    cond do
      conn_ref == state.conn_ref && channel_id == state.list_channel_id ->
        {:noreply, state}

      conn_ref == state.conn_ref && channel_id == state.events_channel_id ->
        {:noreply, %{state | events_last_exit_status: status}}

      conn_ref == state.conn_ref && channel_id == state.container_stats_channel_id ->
        {:noreply, %{state | container_stats_last_exit_status: status}}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(
        {:ssh_cm, conn_ref, {:closed, channel_id}},
        state
      ) do
    cond do
      conn_ref == state.conn_ref && Map.has_key?(state.validation_channels, channel_id) ->
        {val_entry, remaining_validations} = Map.pop(state.validation_channels, channel_id)
        state = %{state | validation_channels: remaining_validations}

        state =
          case val_entry do
            {from, action, buffer}
            when action in [:start, :stop, :restart, :kill, :remove, :inspect] ->
              GenServer.reply(from, {:ok, String.trim(buffer)})

              if action != :inspect do
                schedule_event_refresh(state)
              else
                state
              end

            {from, buffer} ->
              result =
                if String.trim(buffer) == "valid" do
                  :ok
                else
                  {:error, :not_readable_or_not_found}
                end

              GenServer.reply(from, result)
              state
          end

        {:noreply, state}

      conn_ref == state.conn_ref && channel_id == state.list_channel_id ->
        state = cancel_discovery_timer(state)
        raw_buffer = state.list_buffer

        state = %{
          state
          | list_channel_id: nil,
            list_buffer: "",
            telemetry_paused:
              state.telemetry_paused or (state.status != :connected and not state.is_active)
        }

        containers = parse_discovery_output(raw_buffer)

        case start_monitoring_channels(state) do
          {:disconnect, state, reason} ->
            handle_disconnect(state, reason)

          {:ok, state} ->
            Logger.info(
              "Discovered #{length(containers)} containers/services for #{state.profile.id}"
            )

            broadcast_status(state.profile.id, :connected)
            state = %{state | status: :connected}

            custom_containers =
              Enum.map(state.profile.custom_logs || [], fn path ->
                path_str = to_string(path)

                %{
                  id: "file:#{path_str}",
                  name: path_str,
                  image: "file",
                  status: "active",
                  state: "running"
                }
              end)

            all_containers = containers ++ custom_containers
            state = sync_container_workers(state, all_containers)

            if state.telemetry_paused do
              {:noreply, schedule_health_check(state)}
            else
              state = resume_active_container_stream(state, all_containers)

              case maybe_update_container_stats_stream(state) do
                {:disconnect, state, reason} ->
                  handle_disconnect(state, reason)

                {:ok, state} ->
                  {:noreply, schedule_health_check(state)}
              end
            end
        end

      conn_ref == state.conn_ref && channel_id == state.container_stats_channel_id ->
        prev_mode = state.container_stats_mode
        exit_status = state.container_stats_last_exit_status
        opened_at = state.container_stats_opened_at

        Logger.info(
          "SSH Channel closed for container stats on #{state.profile.id} (mode: #{inspect(prev_mode)}, exit_status: #{inspect(exit_status)})"
        )

        stable? =
          is_integer(opened_at) and System.monotonic_time(:millisecond) - opened_at >= 10_000

        state = %{
          state
          | container_stats_channel_id: nil,
            container_stats_buffer: "",
            container_stats_mode: nil,
            container_stats_opened_at: nil,
            container_stats_last_exit_status: nil
        }

        cond do
          prev_mode == :batch and exit_status == 0 and not stable? ->
            state = %{state | batch_stats_unsupported: true}

            if state.enable_metrics and state.status == :connected and not state.telemetry_paused do
              case start_legacy_container_stats_streaming!(state) do
                {:disconnect, disc_state, reason} -> handle_disconnect(disc_state, reason)
                {:ok, next_state} -> {:noreply, next_state}
              end
            else
              {:noreply, state}
            end

          true ->
            state =
              if stable?,
                do: %{
                  state
                  | container_stats_reconnect_delay: state.initial_container_stats_reconnect_delay
                },
                else: state

            should_restart? =
              state.enable_metrics and state.status == :connected and not state.telemetry_paused and
                (prev_mode == :batch or
                   (prev_mode == :legacy and docker_container?(state.active_container_id) and
                      Map.has_key?(state.container_pids, state.active_container_id)))

            state =
              if should_restart?,
                do: schedule_container_stats_reconnect(state),
                else: state

            {:noreply, state}
        end

      conn_ref == state.conn_ref && channel_id == state.metrics_channel_id ->
        Logger.info("SSH Channel closed for metrics on #{state.profile.id}")

        stable? =
          is_integer(state.metrics_opened_at) and
            System.monotonic_time(:millisecond) - state.metrics_opened_at >= 10_000

        state = %{
          state
          | metrics_channel_id: nil,
            metrics_buffer: "",
            metrics_opened_at: nil,
            metrics_reconnect_delay:
              if(stable?,
                do: state.initial_metrics_reconnect_delay,
                else: state.metrics_reconnect_delay
              )
        }

        state =
          if state.enable_metrics and state.status == :connected and not state.telemetry_paused do
            schedule_metrics_reconnect(state)
          else
            state
          end

        {:noreply, state}

      conn_ref == state.conn_ref && channel_id == state.events_channel_id ->
        Logger.info(
          "SSH Channel closed for docker events on #{state.profile.id} (exit_status: #{inspect(state.events_last_exit_status)})"
        )

        stable? =
          is_integer(state.events_opened_at) and
            System.monotonic_time(:millisecond) - state.events_opened_at >= 10_000

        exit_status = state.events_last_exit_status

        state = %{
          state
          | events_channel_id: nil,
            events_buffer: "",
            events_opened_at: nil,
            events_last_exit_status: nil,
            events_reconnect_delay:
              if(stable?,
                do: state.initial_events_reconnect_delay,
                else: state.events_reconnect_delay
              )
        }

        state =
          if state.enable_events and state.status == :connected and exit_status != 127 do
            schedule_events_reconnect(state)
          else
            state
          end

        {:noreply, state}

      conn_ref == state.conn_ref && channel_id == conn_ref ->
        Logger.info("SSH Connection closed for #{state.profile.id}")
        handle_disconnect(state, "Connection closed")

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:ssh_cm, _, _}, state) do
    # Ignore other/spurious SSH connection manager messages
    {:noreply, state}
  end

  # Trigger connection attempt via reconnect timer
  @impl true
  def handle_info(:reconnect, state) do
    {:noreply, state, {:continue, :do_connect}}
  end

  @impl true
  def handle_info(:send_heartbeat, state) do
    if state.conn_ref do
      [state.events_channel_id, state.metrics_channel_id, state.container_stats_channel_id]
      |> Enum.reject(&is_nil/1)
      |> Enum.each(&Caudata.SSHClient.send_heartbeat(state.ssh_client, state.conn_ref, &1))

      {:noreply, schedule_heartbeat(%{state | heartbeat_timer: nil})}
    else
      {:noreply, %{state | heartbeat_timer: nil}}
    end
  end

  @impl true
  def handle_info(:health_check, state) do
    if state.status == :connected && state.conn_ref do
      has_streaming = state.metrics_channel_id || state.events_channel_id

      if has_streaming do
        # Passive check: streaming channels exist, verify we're receiving data
        now = System.system_time(:millisecond)
        last = state.last_activity_at || now

        if now - last > @activity_timeout do
          # Perform non-blocking active check
          async_health_check(self(), state.ssh_client, state.conn_ref)
        end
      else
        # Active check: no streaming channels, verify connection asynchronously
        async_health_check(self(), state.ssh_client, state.conn_ref)
      end
    end

    schedule_health_check_reschedule(state)
  end

  @impl true
  def handle_info({:health_check_result, conn_ref, :ok}, state) do
    if state.conn_ref == conn_ref do
      now = System.system_time(:millisecond)
      {:noreply, %{state | last_activity_at: now}}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:health_check_result, conn_ref, {:error, reason}}, state) do
    cond do
      state.status == :connected && state.conn_ref == conn_ref &&
          match?({:open_error, _, _, _}, reason) ->
        Logger.debug(
          "Health check channel refused for #{state.profile.id}: #{inspect(reason)}, connection is alive"
        )

        {:noreply, %{state | last_activity_at: System.system_time(:millisecond)}}

      state.status == :connected && state.conn_ref == conn_ref ->
        Logger.warning(
          "Health check failed for #{state.profile.id}: #{inspect(reason)}, treating as disconnected"
        )

        handle_disconnect(state, "Health check failed: #{inspect(reason)}")

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:start_container_stats, state) do
    state = %{state | container_stats_timer: nil}

    case start_container_stats_streaming!(state) do
      {:disconnect, state, reason} -> handle_disconnect(state, reason)
      {:ok, new_state} -> {:noreply, new_state}
    end
  end

  @impl true
  def handle_info(:start_log_streaming, state) do
    state = %{state | log_stream_timer: nil}
    new_state = do_start_log_streaming(state)
    {:noreply, new_state}
  end

  @impl true
  def handle_info(:run_event_refresh, state) do
    state = %{state | event_refresh_timer: nil}

    if state.conn_ref do
      do_refresh_containers(state)
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:restart_events_channel, state) do
    state = %{state | events_reconnect_timer: nil}

    if state.enable_events and state.status == :connected and not is_nil(state.conn_ref) and
         is_nil(state.events_channel_id) do
      case start_docker_events_listener!(state) do
        {:disconnect, disc_state, reason} ->
          handle_disconnect(disc_state, reason)

        {:ok, %{events_channel_id: nil} = next_state} ->
          {:noreply, next_state}

        {:ok, next_state} ->
          {:noreply, schedule_event_refresh(next_state)}
      end
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:restart_metrics_channel, state) do
    state = %{state | metrics_reconnect_timer: nil}

    if state.enable_metrics and state.status == :connected and not state.telemetry_paused and
         not is_nil(state.conn_ref) and is_nil(state.metrics_channel_id) do
      case start_metrics_streaming!(state) do
        {:disconnect, disc_state, reason} -> handle_disconnect(disc_state, reason)
        {:ok, next_state} -> {:noreply, next_state}
      end
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:restart_container_stats_channel, state) do
    state = %{state | container_stats_reconnect_timer: nil}

    if state.enable_metrics and state.status == :connected and not state.telemetry_paused and
         not is_nil(state.conn_ref) and is_nil(state.container_stats_channel_id) do
      case start_container_stats_streaming!(state) do
        {:disconnect, disc_state, reason} -> handle_disconnect(disc_state, reason)
        {:ok, next_state} -> {:noreply, next_state}
      end
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:enter_idle, state) do
    state = %{state | idle_timer: nil}

    if not state.is_active and state.status == :connected and not is_nil(state.conn_ref) do
      Logger.info("Server #{state.profile.id} idle, pausing telemetry and background streams")

      state =
        state
        |> cancel_container_stats_timer()
        |> cancel_log_stream_timer()
        |> cancel_metrics_reconnect_timer()
        |> cancel_container_stats_reconnect_timer()
        |> close_metrics_channel(clear_metrics?: false)
        |> close_container_stats_channel()

      Enum.each(state.container_pids, fn {_id, pid} ->
        if Process.alive?(pid), do: Caudata.ContainerWorker.stop_streaming_async(pid)
      end)

      {:noreply,
       %{
         state
         | telemetry_paused: true,
           container_ctm_samples: %{},
           container_net_samples: %{}
       }
       |> schedule_health_check()}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:flush_containers_broadcast, state) do
    state = %{state | broadcast_timer: nil}

    if state.containers_dirty do
      broadcast_containers(state.profile.id, state.containers)
      {:noreply, %{state | containers_dirty: false}}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, %{owns_pool: true, pool: pid} = state) do
    Logger.warning(
      "Owned ConnectionPool exited for #{state.profile.id}: #{inspect(reason)}. Restarting pool..."
    )

    new_pool = start_owned_pool(state.profile, state.ssh_client, state.pool_max_channels)

    Enum.each(state.container_pids, fn {_id, c_pid} ->
      if Process.alive?(c_pid), do: Caudata.ContainerWorker.update_pool(c_pid, new_pool)
    end)

    cond do
      not is_nil(state.conn_ref) and state.share_primary_conn ->
        safe_pool_call(new_pool, :set_primary_conn, fn ->
          Caudata.SSH.ConnectionPool.set_primary_conn(new_pool, state.conn_ref)
        end)

      is_nil(state.conn_ref) ->
        safe_pool_call(new_pool, :suspend, fn ->
          Caudata.SSH.ConnectionPool.suspend(new_pool)
        end)

      true ->
        :ok
    end

    {:noreply, %{state | pool: new_pool}}
  end

  @impl true
  def handle_info(_other, state) do
    # Catch-all to ignore other spurious messages (e.g. {:EXIT, pid, :normal} from Tasks)
    {:noreply, state}
  end

  defp handle_ssh_connected(conn_ref, state) do
    Logger.info("SSH connection established to #{state.profile.id}, discovering containers...")

    # Demonitor old connection if any
    if state.conn_monitor_ref do
      Process.demonitor(state.conn_monitor_ref, [:flush])
    end

    monitor_ref = if is_pid(conn_ref), do: Process.monitor(conn_ref), else: nil

    # Stop/close old channels on existing container workers asynchronously so we don't block
    Enum.each(state.container_pids, fn {_id, pid} ->
      if Process.alive?(pid), do: Caudata.ContainerWorker.stop_streaming_async(pid)
    end)

    safe_pool_call(state.pool, :resume, fn ->
      Caudata.SSH.ConnectionPool.resume(state.pool)
    end)

    if state.share_primary_conn do
      safe_pool_call(state.pool, :set_primary_conn, fn ->
        Caudata.SSH.ConnectionPool.set_primary_conn(state.pool, conn_ref)
      end)
    end

    # Reset stale server-level monitoring channels so they re-subscribe on the new connection
    state =
      state
      |> cancel_event_refresh_timer()
      |> cancel_events_reconnect_timer()
      |> cancel_metrics_reconnect_timer()
      |> cancel_container_stats_reconnect_timer()
      |> close_metrics_channel()
      |> close_events_channel()
      |> close_container_stats_channel()

    case state.ssh_client.open_channel(conn_ref) do
      {:ok, list_channel_id} ->
        wrapped_cmd = Caudata.Shell.wrap_supervised_sudo(@discovery_cmd, state.profile.password)

        case state.ssh_client.exec(
               conn_ref,
               list_channel_id,
               wrapped_cmd
             ) do
          :ok ->
            state =
              state
              |> schedule_discovery_timeout()
              |> schedule_heartbeat()

            {:noreply,
             %{
               state
               | conn_ref: conn_ref,
                 conn_monitor_ref: monitor_ref,
                 list_channel_id: list_channel_id,
                 list_buffer: "",
                 reconnect_delay: @initial_reconnect_delay,
                 auth_failures: 0,
                 events_reconnect_delay: state.initial_events_reconnect_delay,
                 events_opened_at: nil,
                 events_last_exit_status: nil,
                 metrics_reconnect_delay: state.initial_metrics_reconnect_delay,
                 metrics_opened_at: nil,
                 container_stats_reconnect_delay: state.initial_container_stats_reconnect_delay,
                 container_stats_opened_at: nil,
                 container_stats_last_exit_status: nil,
                 batch_stats_unsupported: false,
                 refresh_retry_count: 0
             }}

          {:error, reason} ->
            Logger.warning("Failed to exec discovery on #{state.profile.id}: #{inspect(reason)}")
            state.ssh_client.close_channel(conn_ref, list_channel_id)
            state = %{state | conn_ref: conn_ref, conn_monitor_ref: monitor_ref}
            handle_disconnect(state, "Failed to exec discovery: #{inspect(reason)}")
        end

      {:error, reason} ->
        Logger.warning(
          "Failed to open channel for container list on #{state.profile.id}: #{inspect(reason)}"
        )

        state = %{state | conn_ref: conn_ref, conn_monitor_ref: monitor_ref}
        handle_disconnect(state, "Failed to open discovery channel: #{inspect(reason)}")
    end
  end

  defp schedule_containers_broadcast(state) do
    if state.broadcast_timer do
      state
    else
      timer = Process.send_after(self(), :flush_containers_broadcast, 500)
      %{state | broadcast_timer: timer}
    end
  end

  defp async_health_check(server_pid, ssh_client, conn_ref) do
    Task.start(fn ->
      res = Caudata.SSHClient.probe_connection(ssh_client, conn_ref)
      send(server_pid, {:health_check_result, conn_ref, res})
    end)
  end

  defp schedule_health_check_reschedule(state) do
    {:noreply, schedule_health_check(state)}
  end

  @impl true
  def handle_continue(:do_connect, state) do
    send(self(), :connect)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    _ = Registry.unregister(Caudata.ServerRegistry, state.profile.id)

    state =
      state
      |> cancel_reconnect_timer()
      |> clear_conn_task()
      |> cancel_health_check()
      |> cancel_container_stats_timer()
      |> cancel_log_stream_timer()
      |> cancel_containers_broadcast_timer()
      |> cancel_discovery_timer()
      |> cancel_idle_timer()
      |> cancel_event_refresh_timer()
      |> cancel_events_reconnect_timer()
      |> cancel_metrics_reconnect_timer()
      |> cancel_container_stats_reconnect_timer()

    # Demonitor connection if any
    if state.conn_monitor_ref do
      Process.demonitor(state.conn_monitor_ref, [:flush])
    end

    # 1. Stop all container workers in parallel while SSH connection is still active
    start_time = System.monotonic_time(:millisecond)

    state.container_pids
    |> Enum.map(fn {_id, pid} ->
      Task.async(fn ->
        if Process.alive?(pid) do
          ref = Process.monitor(pid)
          Process.exit(pid, :shutdown)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
          after
            1000 -> :ok
          end
        end
      end)
    end)
    |> Task.await_many(10_000)

    duration = System.monotonic_time(:millisecond) - start_time
    Logger.info("Stopped all container workers for #{state.profile.id} in #{duration}ms")

    # 2. Close parent worker's SSH channels first, then the connection cleanly
    if state.conn_ref do
      close_parent_channels_and_conn(state)
    end

    safe_pool_call(state.pool, :close_all, fn ->
      Caudata.SSH.ConnectionPool.close_all(state.pool)
    end)

    broadcast_status(state.profile.id, :disconnected)
    :ok
  end

  # Helpers

  defp handle_connect_failure(state, reason) do
    case classify_connect_failure(reason) do
      :permanent ->
        Logger.warning(
          "Permanent SSH configuration error for #{state.profile.id}: #{inspect(reason)}. Pausing auto-reconnect."
        )

        stop_auto_reconnect(state)

      :auth ->
        auth_failures = state.auth_failures + 1

        if auth_failures >= @max_auth_failures do
          Logger.warning(
            "Authentication failed #{auth_failures} times for #{state.profile.id}: #{inspect(reason)}. Pausing auto-reconnect to avoid lockout."
          )

          stop_auto_reconnect(%{state | auth_failures: auth_failures})
        else
          # Use a gentler initial backoff on auth errors so transient SSH agent
          # readiness gaps after sleep/wake can recover before pausing.
          auth_delay = max(state.reconnect_delay, @initial_auth_reconnect_delay)

          handle_disconnect(
            %{state | auth_failures: auth_failures, reconnect_delay: auth_delay},
            "Connection failed: #{inspect(reason)}"
          )
        end

      :transient ->
        handle_disconnect(%{state | auth_failures: 0}, "Connection failed: #{inspect(reason)}")
    end
  end

  defp classify_connect_failure(:missing_user), do: :permanent
  defp classify_connect_failure({:options, _}), do: :permanent
  defp classify_connect_failure(:authentication_failed), do: :auth
  defp classify_connect_failure({:authentication_failed, _}), do: :auth

  defp classify_connect_failure(reason) when is_binary(reason) or is_list(reason) do
    msg = reason |> to_string() |> String.downcase()

    if String.contains?(msg, "unable to connect using the available authentication methods") or
         String.contains?(msg, "authentication failed") do
      :auth
    else
      :transient
    end
  rescue
    _ -> :transient
  end

  defp classify_connect_failure(_), do: :transient

  defp stop_auto_reconnect(state) do
    state =
      state
      |> cancel_reconnect_timer()
      |> clear_conn_task()
      |> cancel_health_check()
      |> cancel_heartbeat()
      |> cancel_discovery_timer()
      |> cancel_idle_timer()
      |> cancel_event_refresh_timer()
      |> cancel_events_reconnect_timer()
      |> cancel_metrics_reconnect_timer()
      |> cancel_container_stats_reconnect_timer()

    safe_pool_call(state.pool, :suspend, fn ->
      Caudata.SSH.ConnectionPool.suspend(state.pool)
    end)

    broadcast_status(state.profile.id, :disconnected)

    {:noreply,
     %{
       state
       | status: :disconnected,
         conn_ref: nil,
         conn_monitor_ref: nil,
         reconnect_delay: @initial_reconnect_delay
     }}
  end

  defp handle_disconnect(state, reason) do
    # Reply to any pending validation channels
    Enum.each(state.validation_channels || %{}, fn
      {_ch, {from, _buf}} -> GenServer.reply(from, {:error, :disconnected})
      {_ch, {from, _action, _buf}} -> GenServer.reply(from, {:error, :disconnected})
    end)

    # Demonitor connection if any
    if state.conn_monitor_ref do
      Process.demonitor(state.conn_monitor_ref, [:flush])
    end

    # Close old connections and channels cleanly
    if state.conn_ref do
      if state.ssh_client == Caudata.SSHClient.Native do
        conn_ref = state.conn_ref
        channels = active_parent_channels(state)
        Task.start(fn -> close_native_channels_and_conn(conn_ref, channels) end)
      else
        _ = close_list_channel(state)
        _ = close_events_channel(state)
        _ = close_metrics_channel(state)
        _ = close_container_stats_channel(state)
        _ = state.ssh_client.close(state.conn_ref)
      end
    end

    state =
      state
      |> cancel_container_stats_timer()
      |> cancel_log_stream_timer()
      |> cancel_containers_broadcast_timer()
      |> cancel_reconnect_timer()
      |> clear_conn_task()
      |> cancel_health_check()
      |> cancel_heartbeat()
      |> cancel_discovery_timer()
      |> cancel_idle_timer()
      |> cancel_event_refresh_timer()
      |> cancel_events_reconnect_timer()
      |> cancel_metrics_reconnect_timer()
      |> cancel_container_stats_reconnect_timer()

    # Stop all container streams asynchronously without blocking on individual worker calls
    Enum.each(state.container_pids, fn {_id, pid} ->
      if Process.alive?(pid), do: Caudata.ContainerWorker.stop_streaming_async(pid)
    end)

    safe_pool_call(state.pool, :suspend, fn ->
      Caudata.SSH.ConnectionPool.suspend(state.pool)
    end)

    broadcast_status(state.profile.id, :connecting)

    # Schedule reconnect with exponential backoff + jitter to avoid synchronized reconnect storms
    delay = state.reconnect_delay
    jitter = :rand.uniform(max(1, div(delay, 4)))
    actual_delay = delay + jitter
    next_delay = min(delay * 2, @max_reconnect_delay)

    Logger.info("Reconnecting to #{state.profile.id} in #{actual_delay}ms (reason: #{reason})")
    timer = Process.send_after(self(), :reconnect, actual_delay)

    {:noreply,
     %{
       state
       | status: :connecting,
         conn_ref: nil,
         conn_monitor_ref: nil,
         discovery_timer: nil,
         list_channel_id: nil,
         events_channel_id: nil,
         events_buffer: "",
         events_opened_at: nil,
         events_last_exit_status: nil,
         events_reconnect_delay: state.initial_events_reconnect_delay,
         metrics_reconnect_delay: state.initial_metrics_reconnect_delay,
         metrics_opened_at: nil,
         container_stats_reconnect_delay: state.initial_container_stats_reconnect_delay,
         container_stats_opened_at: nil,
         container_stats_last_exit_status: nil,
         batch_stats_unsupported: false,
         refresh_retry_count: 0,
         metrics_channel_id: nil,
         metrics_buffer: "",
         container_stats_channel_id: nil,
         container_stats_buffer: "",
         container_stats_mode: nil,
         container_ctm_samples: %{},
         container_ctm_env: nil,
         reconnect_delay: next_delay,
         reconnect_timer: timer,
         validation_channels: %{},
         last_activity_at: nil,
         telemetry_paused: not state.is_active
     }}
  end

  defp active_parent_channels(state) do
    [
      state.list_channel_id,
      state.events_channel_id,
      state.metrics_channel_id,
      state.container_stats_channel_id
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp close_native_channels_and_conn(conn_ref, channels) do
    if channels != [] do
      tasks =
        Enum.map(channels, fn channel_id ->
          Task.async(fn ->
            Caudata.SSHClient.Native.close_channel_sync(conn_ref, channel_id, 250)
          end)
        end)

      _ = Task.yield_many(tasks, 350)
      Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
    end

    Caudata.SSHClient.Native.close_sync(conn_ref, 250)
  end

  defp close_parent_channels_and_conn(%{ssh_client: Caudata.SSHClient.Native} = state) do
    close_native_channels_and_conn(state.conn_ref, active_parent_channels(state))
  end

  defp close_parent_channels_and_conn(state) do
    _ = close_list_channel(state)
    _ = close_events_channel(state)
    _ = close_metrics_channel(state)
    _ = close_container_stats_channel(state)
    _ = state.ssh_client.close(state.conn_ref)
  end

  defp schedule_heartbeat(%{ssh_client: client, conn_ref: conn} = state)
       when client in [Caudata.SSHClient.Native, Caudata.LocalClient] and not is_nil(conn) do
    state = cancel_heartbeat(state)
    timer = Process.send_after(self(), :send_heartbeat, @heartbeat_interval)
    %{state | heartbeat_timer: timer}
  end

  defp schedule_heartbeat(state), do: cancel_heartbeat(state)

  defp cancel_heartbeat(state), do: cancel_timer(state, :heartbeat_timer, :send_heartbeat)

  defp close_list_channel(state) do
    if state.list_channel_id && state.conn_ref do
      state.ssh_client.close_channel(state.conn_ref, state.list_channel_id)
    end

    %{state | list_channel_id: nil}
  end

  defp close_events_channel(state) do
    if state.events_channel_id && state.conn_ref do
      state.ssh_client.close_channel(state.conn_ref, state.events_channel_id)
    end

    %{
      state
      | events_channel_id: nil,
        events_buffer: "",
        events_opened_at: nil,
        events_last_exit_status: nil
    }
  end

  defp start_monitoring_channels(state) do
    if state.telemetry_paused do
      start_docker_events_listener(state)
    else
      with {:ok, state} <- start_docker_events_listener(state),
           {:ok, state} <- start_metrics_streaming(state) do
        {:ok, state}
      end
    end
  end

  defp resume_from_idle(state) do
    Logger.info("Server #{state.profile.id} active again, resuming telemetry")

    with {:ok, state} <- start_metrics_streaming(state),
         {:ok, state} <- maybe_update_container_stats_stream(state) do
      state =
        if state.active_container_id || state.active_container_name ||
             state.active_container_service_key do
          resume_active_container_stream(state, state.containers)
        else
          state
        end

      {:noreply, schedule_health_check(state)}
    else
      {:disconnect, state, reason} ->
        handle_disconnect(state, reason)
    end
  end

  defp resume_active_container_stream(
         %{
           active_container_id: nil,
           active_container_name: nil,
           active_container_service_key: nil
         } = state,
         _all_containers
       ),
       do: state

  defp resume_active_container_stream(state, all_containers) do
    # Look for active container by ID first, then by exact name, then by Docker service label
    active_c =
      (state.active_container_id &&
         Enum.find(all_containers, &(to_string(&1.id) == state.active_container_id))) ||
        (state.active_container_name &&
           Enum.find(all_containers, &(to_string(&1.name) == state.active_container_name))) ||
        (state.active_container_service_key &&
           (Enum.find(
              all_containers,
              &(Map.get(&1, :service_key) == state.active_container_service_key and
                  Map.get(&1, :state) == "running")
            ) ||
              Enum.find(
                all_containers,
                &(Map.get(&1, :service_key) == state.active_container_service_key)
              )))

    if active_c do
      old_id = state.active_container_id
      new_id = to_string(active_c.id)
      new_name = to_string(active_c.name)
      new_service_key = Map.get(active_c, :service_key) || state.active_container_service_key

      state =
        if old_id != new_id do
          Logger.info(
            "Container rebuilt across disconnect: #{inspect(old_id)} -> #{new_id} for #{new_name}"
          )

          Phoenix.PubSub.broadcast(
            Caudata.PubSub,
            "servers",
            {:container_rebuilt, state.profile.id, new_name, old_id, new_id}
          )

          if Process.whereis(Caudata.LogStore) do
            Caudata.LogStore.clear_logs("#{state.profile.id}/#{new_id}")
          end

          %{
            state
            | active_container_id: new_id,
              active_container_name: new_name,
              active_container_service_key: new_service_key
          }
        else
          %{state | active_container_service_key: new_service_key}
        end

      # Delegate stopped-container log-fetching to ContainerWorker so newly rebuilt
      # containers that exited before discovery completes still fetch their crash logs.
      case Map.fetch(state.container_pids, state.active_container_id) do
        {:ok, pid} ->
          # Async cast keeps ServerWorker unblocked and strictly ordered behind :stop_streaming.
          Caudata.ContainerWorker.start_streaming_async(pid, state.conn_ref)
          state

        :error ->
          state
      end
    else
      # Preserve active_container_id / active_container_name / active_container_service_key
      # so a subsequent refresh or reconnect after a rebuild gap can still match and resume.
      state
    end
  end

  defp start_docker_events_listener(state) do
    # Only start the listener if it isn't already running. Each container
    # rebuild triggers a full list refresh, which flows through the closed-list
    # channel handler and reaches here. Restarting the events stream on every
    # refresh would close the long-lived `docker events` channel and could drop
    # events that arrive during the restart window.
    if state.events_channel_id do
      {:ok, state}
    else
      start_docker_events_listener!(state)
    end
  end

  defp start_docker_events_listener!(state) do
    state = cancel_events_reconnect_timer(state)

    if state.enable_events && state.conn_ref do
      Logger.info("Starting docker events listener for #{state.profile.id}...")

      case state.ssh_client.open_channel(state.conn_ref) do
        {:ok, events_channel_id} ->
          event_cmd =
            "docker events --filter 'type=container' --filter 'event=start' --filter 'event=die' --filter 'event=destroy' --filter 'event=stop' --filter 'event=restart' --format '{{json .}}'"

          wrapped_cmd = Caudata.Shell.wrap_supervised_sudo(event_cmd, state.profile.password)

          case state.ssh_client.exec(state.conn_ref, events_channel_id, wrapped_cmd) do
            :ok ->
              {:ok,
               %{
                 state
                 | events_channel_id: events_channel_id,
                   events_buffer: "",
                   events_opened_at: System.monotonic_time(:millisecond),
                   events_last_exit_status: nil
               }}

            {:error, reason} ->
              Logger.warning(
                "Failed to exec docker events command on #{state.profile.id}: #{inspect(reason)}"
              )

              state.ssh_client.close_channel(state.conn_ref, events_channel_id)

              case maybe_fatal_disconnect(state, reason, "Failed to exec docker events") do
                {:ok, next_state} -> {:ok, schedule_events_reconnect(next_state)}
                other -> other
              end
          end

        {:error, reason} ->
          Logger.warning(
            "Failed to open channel for docker events on #{state.profile.id}: #{inspect(reason)}"
          )

          case maybe_fatal_disconnect(state, reason, "Failed to open docker events channel") do
            {:ok, next_state} -> {:ok, schedule_events_reconnect(next_state)}
            other -> other
          end
      end
    else
      {:ok, state}
    end
  end

  defp close_metrics_channel(state, opts \\ []) do
    state = cancel_metrics_reconnect_timer(state)

    if state.metrics_channel_id && state.conn_ref do
      state.ssh_client.close_channel(state.conn_ref, state.metrics_channel_id)
    end

    if Keyword.get(opts, :clear_metrics?, true) do
      %{state | metrics_channel_id: nil, metrics_buffer: "", metrics: nil, metrics_opened_at: nil}
    else
      %{state | metrics_channel_id: nil, metrics_buffer: "", metrics_opened_at: nil}
    end
  end

  defp start_metrics_streaming(state) do
    # Only start the metrics stream if it isn't already running, to avoid
    # restarting the (expensive) remote metrics loop on every list refresh.
    if state.metrics_channel_id do
      {:ok, state}
    else
      start_metrics_streaming!(state)
    end
  end

  defp start_metrics_streaming!(state) do
    state = cancel_metrics_reconnect_timer(state)

    if state.enable_metrics && state.conn_ref do
      Logger.info("Starting real-time metrics collector for #{state.profile.id}...")

      case state.ssh_client.open_channel(state.conn_ref) do
        {:ok, metrics_channel_id} ->
          # Run the metrics loop
          metrics_cmd = """
          prev_total=0
          prev_idle=0
          prev_rx=0
          prev_tx=0
          disk_info="0 0 0"
          disk_counter=0

          is_darwin=0
          ncpu=1
          if [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
            is_darwin=1
            ncpu=$(sysctl -n hw.ncpu 2>/dev/null || echo 1)
          fi

          while true; do
            curr_rx=0
            curr_tx=0

            if [ "$is_darwin" -eq 1 ]; then
              # macOS CPU (lightweight ps calculation instead of heavy top -l 1)
              cpu_pct=$(ps -A -o %cpu 2>/dev/null | awk -v n="$ncpu" '{s+=$1} END {v=s/n; printf "%.0f\\n", (v > 100 ? 100 : v)}')
              cpu_pct=${cpu_pct:-0}

              # macOS RAM (single vm_stat invocation)
              set -- $(vm_stat 2>/dev/null | awk '
                /page size of/ { ps = $8; gsub(/[ bytes)]/, "", ps) }
                /Pages active/ { a = $3; gsub(/\./, "", a) }
                /Pages wired/ { w = $4; gsub(/\./, "", w) }
                /occupied by compressor/ { c = $5; gsub(/\./, "", c) }
                END { print (ps > 0 ? ps : 16384), a+0, w+0, c+0 }
              ')
              page_size=${1:-16384}
              active=${2:-0}
              wired=${3:-0}
              compressed=${4:-0}

              ram_used=$(( (active + wired + compressed) * page_size / 1024 ))
              ram_total=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1024 ))
              if [ "$ram_total" -gt 0 ]; then
                ram_pct=$(( ram_used * 100 / ram_total ))
              else
                ram_pct=0
              fi

              # macOS Network
              net_data=$(netstat -ibn 2>/dev/null | awk '$1 !~ /^lo/ && $3 ~ /^<Link/ { if (NF >= 11) {rx += $7; tx += $10} else {rx += $6; tx += $9} } END { printf "%.0f %.0f\\n", rx, tx }')
              set -- $net_data
              curr_rx=${1:-0}
              curr_tx=${2:-0}
            else
              # Linux CPU
              if [ -f /proc/stat ]; then
                user=0; nice=0; system=0; idle=0; iowait=0; irq=0; softirq=0; steal=0
                read -r _ user nice system idle iowait irq softirq steal _ < /proc/stat
                total=$((${user:-0} + ${nice:-0} + ${system:-0} + ${idle:-0} + ${iowait:-0} + ${irq:-0} + ${softirq:-0} + ${steal:-0}))
                diff_idle=$((${idle:-0} - ${prev_idle:-0}))
                diff_total=$((${total:-0} - ${prev_total:-0}))
                if [ "${prev_total:-0}" -gt 0 ] && [ "${diff_total:-0}" -gt 0 ]; then
                  cpu_pct=$((100 - (diff_idle * 100) / diff_total))
                else
                  cpu_pct=0
                fi
                prev_total=$total
                prev_idle=$idle
              else
                cpu_pct=0
              fi

              # Linux RAM
              ram_total=0
              ram_used=0
              ram_pct=0
              if [ -f /proc/meminfo ]; then
                set -- $(awk '/^MemTotal:/ { t=$2 } /^MemAvailable:/ { a=$2 } /^MemFree:/ { f=$2 } /^Cached:/ { c=$2 } /^Buffers:/ { b=$2 } END { if (a == 0) a = f + c + b; u = (t > a ? t - a : 0); p = (t > 0 ? int(u * 100 / t) : 0); printf "%d %d %d", t+0, u, p }' /proc/meminfo)
                ram_total=${1:-0}
                ram_used=${2:-0}
                ram_pct=${3:-0}
              elif command -v free >/dev/null 2>&1; then
                ram_info=$(free -k | awk '/Mem:/ {print $2" "$3}')
                ram_total=$(echo "$ram_info" | awk '{print $1}')
                ram_used=$(echo "$ram_info" | awk '{print $2}')
                ram_total=${ram_total:-0}
                ram_used=${ram_used:-0}
                if [ "${ram_total:-0}" -gt 0 ]; then
                  ram_pct=$((ram_used * 100 / ram_total))
                fi
              fi

              # Linux Network
              if [ -f /proc/net/dev ]; then
                net_data=$(awk '/:/ && $1 !~ /^(lo|docker|veth|br-)/ { sub(/.*:/, ""); rx += $1; tx += $9 } END { printf "%.0f %.0f\\n", rx, tx }' /proc/net/dev 2>/dev/null)
                set -- $net_data
                curr_rx=${1:-0}
                curr_tx=${2:-0}
              fi
            fi

            curr_rx=${curr_rx:-0}
            curr_tx=${curr_tx:-0}
            if [ "${prev_rx:-0}" -gt 0 ] || [ "${prev_tx:-0}" -gt 0 ]; then
              rx_diff=$((curr_rx - prev_rx))
              tx_diff=$((curr_tx - prev_tx))
              if [ "$rx_diff" -lt 0 ]; then rx_diff=0; fi
              if [ "$tx_diff" -lt 0 ]; then tx_diff=0; fi
              net_rx_b=$((rx_diff / 2))
              net_tx_b=$((tx_diff / 2))
            else
              net_rx_b=0
              net_tx_b=0
            fi
            prev_rx=$curr_rx
            prev_tx=$curr_tx

            # Disk - check once every ~60 seconds (when disk_counter == 0)
            if [ "$disk_counter" -eq 0 ]; then
              if [ "$is_darwin" -eq 1 ]; then
                target_dir="$HOME"
              else
                target_dir="/"
              fi
              curr_disk_info=$(df -k -P "$target_dir" | awk 'NR==2 {print $2" "$3" "$5}' | tr -d '%')
              if [ -n "$curr_disk_info" ]; then
                disk_info=$curr_disk_info
              fi
            fi
            disk_counter=$(( (disk_counter + 1) % 30 ))

            echo "METRICS: $cpu_pct $ram_pct $ram_total $ram_used $disk_info $net_rx_b $net_tx_b"

            sleep 2
          done
          """

          wrapped_metrics_cmd = Caudata.Shell.wrap_supervised(metrics_cmd)

          case state.ssh_client.exec(state.conn_ref, metrics_channel_id, wrapped_metrics_cmd) do
            :ok ->
              {:ok,
               %{
                 state
                 | metrics_channel_id: metrics_channel_id,
                   metrics_buffer: "",
                   metrics_opened_at: System.monotonic_time(:millisecond)
               }}

            {:error, reason} ->
              Logger.warning(
                "Failed to exec metrics command on #{state.profile.id}: #{inspect(reason)}"
              )

              state.ssh_client.close_channel(state.conn_ref, metrics_channel_id)

              case maybe_fatal_disconnect(state, reason, "Failed to exec metrics command") do
                {:ok, next_state} -> {:ok, schedule_metrics_reconnect(next_state)}
                other -> other
              end
          end

        {:error, reason} ->
          Logger.warning(
            "Failed to open channel for metrics on #{state.profile.id}: #{inspect(reason)}"
          )

          case maybe_fatal_disconnect(state, reason, "Failed to open metrics channel") do
            {:ok, next_state} -> {:ok, schedule_metrics_reconnect(next_state)}
            other -> other
          end
      end
    else
      {:ok, state}
    end
  end

  defp handle_metrics_line(line, state) do
    clean_line =
      line
      |> LogSanitizer.strip_ansi_escapes()
      |> String.replace("\r", "")
      |> String.trim()

    cond do
      String.starts_with?(clean_line, "METRICS:") ->
        case String.split(clean_line, " ", trim: true) do
          [
            "METRICS:",
            cpu,
            ram,
            total_ram,
            used_ram,
            total_disk_kb,
            used_disk_kb,
            _disk_pct | rest
          ] ->
            try do
              cpu_val = String.to_integer(cpu)
              ram_val = String.to_integer(ram)

              total_ram_val = String.to_integer(total_ram)
              used_ram_val = String.to_integer(used_ram)

              total_disk_val = String.to_integer(total_disk_kb)
              used_disk_val = String.to_integer(used_disk_kb)

              disk_val =
                if total_disk_val > 0 do
                  round(used_disk_val * 100 / total_disk_val)
                else
                  0
                end

              # Convert KB to GB
              total_ram_gb = Float.round(total_ram_val / (1024 * 1024), 1)
              used_ram_gb = Float.round(used_ram_val / (1024 * 1024), 1)

              total_disk_gb = round(total_disk_val / (1024 * 1024))
              used_disk_gb = Float.round(used_disk_val / (1024 * 1024), 1)

              {net_rx_kb, net_tx_kb} =
                case rest do
                  [rx_str, tx_str | _] ->
                    {String.to_integer(rx_str), String.to_integer(tx_str)}

                  _ ->
                    {0, 0}
                end

              metrics =
                {cpu_val, ram_val, used_ram_gb, total_ram_gb, disk_val, used_disk_gb,
                 total_disk_gb, net_rx_kb, net_tx_kb}

              # Update state
              new_state = %{state | metrics: metrics}

              # Broadcast metrics to UI
              broadcast_metrics(state.profile.id, metrics)

              new_state
            rescue
              _ -> state
            end

          _ ->
            state
        end

      String.starts_with?(clean_line, "CTM_HDR: ") ->
        apply_ctm_env(clean_line, state)

      String.starts_with?(clean_line, "CTM: ") ->
        apply_ctm_sample(clean_line, state)

      String.starts_with?(clean_line, "CONTAINER_METRICS:") ->
        case String.split(clean_line, " | ") do
          [prefix_id, cpu_val, mem_val, net_bytes_str | _] ->
            id =
              prefix_id
              |> String.replace_prefix("CONTAINER_METRICS:", "")
              |> String.trim()

            cpu_val = String.trim(cpu_val)
            mem_val = String.trim(mem_val)

            {curr_rx, curr_tx} =
              case String.split(String.trim(net_bytes_str), " ", trim: true) do
                [rx_s, tx_s | _] ->
                  case {Integer.parse(rx_s), Integer.parse(tx_s)} do
                    {{rx, _}, {tx, _}} -> {rx, tx}
                    _ -> {0, 0}
                  end

                _ ->
                  {0, 0}
              end

            now_ms = System.monotonic_time(:millisecond)
            samples = state.container_net_samples || %{}

            {rx_speed, tx_speed, updated_samples} =
              case Map.get(samples, id) do
                {prev_rx, prev_tx, prev_ms} when now_ms - prev_ms <= 10_000 ->
                  elapsed_ms = max(now_ms - prev_ms, 100)
                  dt = elapsed_ms / 1000.0
                  rx_diff = max(curr_rx - prev_rx, 0)
                  tx_diff = max(curr_tx - prev_tx, 0)
                  rx_spd = round(rx_diff / dt)
                  tx_spd = round(tx_diff / dt)
                  {rx_spd, tx_spd, Map.put(samples, id, {curr_rx, curr_tx, now_ms})}

                _ ->
                  {0, 0, Map.put(samples, id, {curr_rx, curr_tx, now_ms})}
              end

            updated_containers =
              if id != "" do
                Enum.map(state.containers, fn container ->
                  if match_container_id?(container.id, id) do
                    container
                    |> Map.put(:cpu_text, cpu_val)
                    |> Map.put(:ram_text, mem_val)
                    |> Map.put(:net_rx_speed, rx_speed)
                    |> Map.put(:net_tx_speed, tx_speed)
                  else
                    container
                  end
                end)
              else
                state.containers
              end

            state = %{state | container_net_samples: updated_samples}

            if updated_containers != state.containers do
              state = %{state | containers: updated_containers, containers_dirty: true}
              schedule_containers_broadcast(state)
            else
              state
            end

          _ ->
            state
        end

      true ->
        state
    end
  end

  # Applies the batch collector's environment line: `{host_memtotal_kb, ncpu}`.
  defp apply_ctm_env(line, state) do
    case Caudata.ContainerStats.parse_hdr_line(line) do
      {memtotal_kb, ncpu} -> %{state | container_ctm_env: {memtotal_kb, ncpu}}
      nil -> state
    end
  end

  # Applies one raw CTM counter sample, deriving the docker-stats-equivalent
  # values client-side: working-set memory, CPU percent of all host cores and
  # network rates, all from deltas against the previous sample of that container.
  defp apply_ctm_sample(line, state) do
    case Caudata.ContainerStats.parse_ctm_line(line) do
      nil ->
        state

      sample ->
        %{id: id} = sample

        # Ignore samples for unknown or already-exited containers so in-flight
        # CTM lines arriving after a `die` event cannot resurrect stale stats.
        has_running_match? =
          id != "" and
            Enum.any?(state.containers, fn c ->
              Map.get(c, :state) == "running" and match_container_id?(c.id, id)
            end)

        if has_running_match? do
          ncpu =
            case state.container_ctm_env do
              {_total_kb, ncpu} -> ncpu
              nil -> 1
            end

          samples = state.container_ctm_samples || %{}

          {cpu_text, rx_speed, tx_speed, updated_samples} =
            case Map.get(samples, id) do
              {prev_ts, prev_cpu, prev_rx, prev_tx} when sample.ts_ms > prev_ts ->
                dt_ms = sample.ts_ms - prev_ts
                dt_s = dt_ms / 1000.0

                cpu_pct =
                  Caudata.ContainerStats.cpu_percent(prev_cpu, sample.cpu_usec, dt_ms, ncpu)

                rx_spd = round(max(sample.rx_bytes - prev_rx, 0) / dt_s)
                tx_spd = round(max(sample.tx_bytes - prev_tx, 0) / dt_s)

                cpu_text = Caudata.ContainerStats.format_cpu(cpu_pct)

                next =
                  Map.put(
                    samples,
                    id,
                    {sample.ts_ms, sample.cpu_usec, sample.rx_bytes, sample.tx_bytes}
                  )

                {cpu_text, rx_spd, tx_spd, next}

              _ ->
                next =
                  Map.put(
                    samples,
                    id,
                    {sample.ts_ms, sample.cpu_usec, sample.rx_bytes, sample.tx_bytes}
                  )

                # No previous sample yet, or timestamp did not advance (reboot,
                # duplicate line, unreadable /proc/uptime): re-baseline without
                # computing spikes, and keep any existing cpu_text.
                {nil, 0, 0, next}
            end

          # Effective limit for display: the container limit when set, otherwise
          # the host total — matching what `docker stats` shows as the denominator.
          limit_bytes =
            cond do
              sample.mem_max_bytes > 0 ->
                sample.mem_max_bytes

              state.container_ctm_env != nil ->
                {memtotal_kb, _ncpu} = state.container_ctm_env
                memtotal_kb * 1024

              true ->
                0
            end

          working = Caudata.ContainerStats.working_set(sample.mem_bytes, sample.file_bytes)
          ram_text = Caudata.ContainerStats.format_mem_pair(working, limit_bytes)

          updated_containers =
            Enum.map(state.containers, fn container ->
              if Map.get(container, :state) == "running" and
                   match_container_id?(container.id, id) do
                container
                |> Map.put(:cpu_text, cpu_text || Map.get(container, :cpu_text) || "--")
                |> Map.put(:ram_text, ram_text)
                |> Map.put(:ram_bytes, working)
                |> Map.put(:ram_limit_bytes, limit_bytes)
                |> Map.put(:net_rx_speed, rx_speed)
                |> Map.put(:net_tx_speed, tx_speed)
              else
                container
              end
            end)

          state = %{state | container_ctm_samples: updated_samples}

          if updated_containers != state.containers do
            state = %{state | containers: updated_containers, containers_dirty: true}
            schedule_containers_broadcast(state)
          else
            state
          end
        else
          state
        end
    end
  end

  defp broadcast_metrics(source_id, metrics) do
    Phoenix.PubSub.broadcast(
      Caudata.PubSub,
      "servers",
      {:metrics_updated, source_id, metrics}
    )
  end

  defp handle_docker_event(line, state) do
    case Jason.decode(line) do
      {:ok, data} when is_map(data) ->
        status = Map.get(data, "Action") || Map.get(data, "status")

        actor = Map.get(data, "Actor") || %{}
        id = Map.get(actor, "ID") || Map.get(data, "id") || Map.get(data, "ID")

        attributes = Map.get(actor, "Attributes") || %{}
        name = Map.get(attributes, "name")
        service_key = extract_service_key(attributes)

        if status && id && name do
          process_parsed_event(state, status, id, name, service_key)
        else
          state
        end

      _ ->
        state
    end
  end

  defp process_parsed_event(state, "start", id, name, service_key) do
    # If the rebuilt container replaces the one currently being viewed (by exact name
    # or by Docker service label when the old container is no longer running), transition
    # active tracking so log streaming follows the new container once refresh confirms it.
    same_name_rebuild? =
      state.active_container_name != nil && state.active_container_name == name &&
        state.active_container_id != id

    same_service_rebuild? =
      state.active_container_service_key != nil &&
        service_key == state.active_container_service_key &&
        state.active_container_id != id &&
        not active_container_present?(state) &&
        not container_present?(state, id)

    state =
      if same_name_rebuild? or same_service_rebuild? do
        old_active_id = state.active_container_id

        Logger.info(
          "Docker container rebuilt: #{inspect(old_active_id)} -> #{id} for name: #{name}"
        )

        Phoenix.PubSub.broadcast(
          Caudata.PubSub,
          "servers",
          {:container_rebuilt, state.profile.id, name, old_active_id, id}
        )

        source_id = "#{state.profile.id}/#{id}"

        if Process.whereis(Caudata.LogStore) do
          Caudata.LogStore.clear_logs(source_id)
        end

        %{
          state
          | active_container_id: id,
            active_container_name: name,
            active_container_service_key: service_key || state.active_container_service_key
        }
      else
        state
      end

    # Always reload the authoritative container list (coalesced across rapid bursts)
    # instead of incrementally patching it.
    schedule_event_refresh(state)
  end

  defp process_parsed_event(state, "die", id, _name, _service_key) do
    case Map.fetch(state.container_pids, id) do
      {:ok, pid} ->
        if Process.alive?(pid) do
          _ = Caudata.ContainerWorker.stop_streaming_async(pid)
          :ok
        end

      :error ->
        :ok
    end

    updated_containers =
      Enum.map(state.containers, fn c ->
        if c.id == id do
          c
          |> Map.put(:status, "Exited")
          |> Map.put(:state, "exited")
          |> clear_container_stats_fields()
        else
          c
        end
      end)

    state = drop_container_stat_samples(state, id)
    sync_container_workers(state, updated_containers)
  end

  defp process_parsed_event(state, "destroy", id, _name, _service_key) do
    case Map.fetch(state.container_pids, id) do
      {:ok, pid} ->
        if Process.alive?(pid) do
          _ = Caudata.ContainerWorker.stop_streaming_async(pid)
          :ok
        end

      :error ->
        :ok
    end

    updated_containers = Enum.reject(state.containers, &(&1.id == id))
    state = drop_container_stat_samples(state, id)
    state = sync_container_workers(state, updated_containers)

    # Blue-green switchover: if the active container was destroyed and a running
    # replacement with the same Docker service label already exists, follow it.
    if state.active_container_id == id && state.active_container_service_key != nil do
      case Enum.find(
             state.containers,
             &(Map.get(&1, :service_key) == state.active_container_service_key and
                 Map.get(&1, :state) == "running")
           ) do
        nil ->
          state

        replacement ->
          new_id = to_string(replacement.id)
          new_name = to_string(replacement.name)

          Logger.info(
            "Docker blue-green container switchover: #{id} -> #{new_id} for name: #{new_name}"
          )

          Phoenix.PubSub.broadcast(
            Caudata.PubSub,
            "servers",
            {:container_rebuilt, state.profile.id, new_name, id, new_id}
          )

          state = %{state | active_container_id: new_id, active_container_name: new_name}

          if not state.telemetry_paused do
            case Map.fetch(state.container_pids, new_id) do
              {:ok, pid} -> Caudata.ContainerWorker.start_streaming_async(pid, state.conn_ref)
              :error -> :ok
            end
          end

          state
      end
    else
      state
    end
  end

  defp process_parsed_event(state, "stop", id, name, service_key) do
    process_parsed_event(state, "die", id, name, service_key)
  end

  defp process_parsed_event(state, "restart", id, name, service_key) do
    process_parsed_event(state, "start", id, name, service_key)
  end

  defp process_parsed_event(state, _status, _id, _name, _service_key) do
    state
  end

  defp active_container_present?(%{active_container_id: nil}), do: false
  defp active_container_present?(state), do: container_present?(state, state.active_container_id)

  defp container_present?(state, id) do
    id_str = to_string(id)
    Enum.any?(state.containers, &(to_string(&1.id) == id_str))
  end

  defp parse_docker_labels(labels) when is_map(labels), do: labels

  defp parse_docker_labels(labels) when is_binary(labels) and labels != "" do
    labels
    |> String.split(",", trim: true)
    |> Enum.reduce(%{}, fn entry, acc ->
      case String.split(entry, "=", parts: 2) do
        [k, v] when k != "" -> Map.put(acc, k, v)
        _ -> acc
      end
    end)
  end

  defp parse_docker_labels(_), do: %{}

  defp extract_service_key(labels) when is_map(labels) do
    cond do
      is_binary(labels["com.docker.swarm.service.name"]) and
          labels["com.docker.swarm.service.name"] != "" ->
        {:swarm, labels["com.docker.swarm.service.name"]}

      is_binary(labels["coolify.applicationId"]) and labels["coolify.applicationId"] != "" ->
        {:coolify_app, labels["coolify.applicationId"]}

      is_binary(labels["coolify.resourceName"]) and labels["coolify.resourceName"] != "" ->
        {:coolify_resource, labels["coolify.resourceName"]}

      is_binary(labels["com.docker.compose.project"]) and
        labels["com.docker.compose.project"] != "" and
        is_binary(labels["com.docker.compose.service"]) and
          labels["com.docker.compose.service"] != "" ->
        {:compose, labels["com.docker.compose.project"], labels["com.docker.compose.service"]}

      is_binary(labels["service"]) and labels["service"] != "" and
        is_binary(labels["role"]) and labels["role"] != "" ->
        {:kamal, labels["service"], labels["role"]}

      true ->
        nil
    end
  end

  defp extract_service_key(_), do: nil

  defp maybe_put_service_key(container, labels_raw) do
    case labels_raw |> parse_docker_labels() |> extract_service_key() do
      nil -> container
      key -> Map.put(container, :service_key, key)
    end
  end

  defp parse_discovery_output(buffer) do
    lines = String.split(buffer, ["\r\n", "\n"])

    has_headers =
      Enum.any?(lines, fn line ->
        trimmed = String.trim(line)
        trimmed in ["===DOCKER===", "===OS===", "===SYSTEMD===", "===LAUNCHD==="]
      end)

    if has_headers do
      initial_state = %{
        section: nil,
        docker_lines: [],
        os: nil,
        systemd_lines: [],
        launchd_lines: []
      }

      parsed =
        Enum.reduce(lines, initial_state, fn line, acc ->
          trimmed = String.trim(line)

          case trimmed do
            "===DOCKER===" ->
              %{acc | section: :docker}

            "===OS===" ->
              %{acc | section: :os}

            "===SYSTEMD===" ->
              %{acc | section: :systemd}

            "===LAUNCHD===" ->
              %{acc | section: :launchd}

            "" ->
              acc

            other ->
              case acc.section do
                :docker -> %{acc | docker_lines: [other | acc.docker_lines]}
                :os -> %{acc | os: other}
                :systemd -> %{acc | systemd_lines: [other | acc.systemd_lines]}
                :launchd -> %{acc | launchd_lines: [other | acc.launchd_lines]}
                _ -> acc
              end
          end
        end)

      docker_containers =
        parsed.docker_lines
        |> Enum.reverse()
        |> Enum.flat_map(fn line ->
          case Jason.decode(line) do
            {:ok, %{"ID" => id, "Names" => names} = map} ->
              [
                %{
                  id: id,
                  name: names,
                  image: Map.get(map, "Image", ""),
                  status: Map.get(map, "Status", ""),
                  state: Map.get(map, "State", "")
                }
                |> maybe_put_service_key(Map.get(map, "Labels"))
              ]

            _ ->
              []
          end
        end)

      systemd_services =
        parsed.systemd_lines
        |> Enum.reverse()
        |> Enum.flat_map(fn line ->
          parts = String.split(line, ~r/\s+/, trim: true)

          case parts do
            [service_name | _] ->
              if String.ends_with?(service_name, ".service") do
                [
                  %{
                    id: "systemd:#{service_name}",
                    name: service_name,
                    image: "systemd",
                    status: "active",
                    state: "running"
                  }
                ]
              else
                []
              end

            _ ->
              []
          end
        end)

      launchd_services =
        parsed.launchd_lines
        |> Enum.reverse()
        |> Enum.flat_map(fn line ->
          parts = String.split(line, ~r/\s+/, trim: true)

          case parts do
            [_pid, _status, label] ->
              if label != "Label" do
                [
                  %{
                    id: "launchd:#{label}",
                    name: label,
                    image: "launchd",
                    status: "active",
                    state: "running"
                  }
                ]
              else
                []
              end

            _ ->
              []
          end
        end)

      Enum.uniq_by(docker_containers ++ systemd_services ++ launchd_services, & &1.id)
    else
      Enum.flat_map(lines, fn line ->
        trimmed = String.trim(line)

        case Jason.decode(trimmed) do
          {:ok, %{"ID" => id, "Names" => names} = map} ->
            [
              %{
                id: id,
                name: names,
                image: Map.get(map, "Image", ""),
                status: Map.get(map, "Status", ""),
                state: Map.get(map, "State", "")
              }
              |> maybe_put_service_key(Map.get(map, "Labels"))
            ]

          _ ->
            []
        end
      end)
    end
  end

  defp schedule_discovery_timeout(state) do
    state = cancel_discovery_timer(state)
    timer = Process.send_after(self(), :discovery_timeout, @discovery_timeout)
    %{state | discovery_timer: timer}
  end

  defp cancel_discovery_timer(state),
    do: cancel_timer(state, :discovery_timer, :discovery_timeout)

  defp start_owned_pool(profile, ssh_client, max_channels_per_conn) do
    {:ok, pool_pid} =
      Caudata.SSH.ConnectionPool.start_link(
        profile: profile,
        ssh_client: ssh_client,
        max_channels_per_conn: max_channels_per_conn
      )

    pool_pid
  end

  defp safe_pool_call(pool, op, fun) do
    if is_pid(pool) and Process.alive?(pool) do
      try do
        fun.()
      catch
        :exit, reason ->
          Logger.warning("ConnectionPool.#{op} failed: #{inspect(reason)}")
          :error
      end
    else
      :ok
    end
  end

  defp clear_conn_task(state) do
    if state.conn_task_monitor_ref do
      Process.demonitor(state.conn_task_monitor_ref, [:flush])
    end

    %{state | conn_task_ref: nil, conn_task_monitor_ref: nil}
  end

  defp maybe_fatal_disconnect(state, reason, context) do
    if Caudata.SSHClient.connection_fatal_error?(reason) do
      {:disconnect, state, "#{context}: #{inspect(reason)}"}
    else
      {:ok, state}
    end
  end

  defp cancel_reconnect_timer(state), do: cancel_timer(state, :reconnect_timer, :reconnect)

  defp cancel_idle_timer(state), do: cancel_timer(state, :idle_timer, :enter_idle)

  defp cancel_event_refresh_timer(state),
    do: cancel_timer(state, :event_refresh_timer, :run_event_refresh)

  defp cancel_events_reconnect_timer(state),
    do: cancel_timer(state, :events_reconnect_timer, :restart_events_channel)

  defp cancel_metrics_reconnect_timer(state),
    do: cancel_timer(state, :metrics_reconnect_timer, :restart_metrics_channel)

  defp cancel_container_stats_reconnect_timer(state),
    do: cancel_timer(state, :container_stats_reconnect_timer, :restart_container_stats_channel)

  defp schedule_event_refresh(state) do
    if state.event_refresh_debounce_delay == 0 do
      GenServer.cast(self(), :refresh_containers)
      state
    else
      schedule_event_refresh(state, state.event_refresh_debounce_delay)
    end
  end

  defp schedule_event_refresh(state, delay) when is_integer(delay) and delay >= 0 do
    if state.event_refresh_timer do
      state
    else
      timer = Process.send_after(self(), :run_event_refresh, delay)
      %{state | event_refresh_timer: timer}
    end
  end

  defp schedule_events_reconnect(state) do
    state = cancel_events_reconnect_timer(state)
    delay = state.events_reconnect_delay
    next_delay = min(delay * 2, @max_events_reconnect_delay)
    Logger.info("Scheduling docker events reconnect for #{state.profile.id} in #{delay}ms")
    timer = Process.send_after(self(), :restart_events_channel, delay)
    %{state | events_reconnect_timer: timer, events_reconnect_delay: next_delay}
  end

  defp schedule_metrics_reconnect(state) do
    state = cancel_metrics_reconnect_timer(state)
    delay = state.metrics_reconnect_delay
    next_delay = min(delay * 2, @max_events_reconnect_delay)
    Logger.info("Scheduling metrics channel reconnect for #{state.profile.id} in #{delay}ms")
    timer = Process.send_after(self(), :restart_metrics_channel, delay)
    %{state | metrics_reconnect_timer: timer, metrics_reconnect_delay: next_delay}
  end

  defp schedule_container_stats_reconnect(state) do
    state = cancel_container_stats_reconnect_timer(state)
    delay = state.container_stats_reconnect_delay
    next_delay = min(delay * 2, @max_events_reconnect_delay)

    Logger.info(
      "Scheduling container stats channel reconnect for #{state.profile.id} in #{delay}ms"
    )

    timer = Process.send_after(self(), :restart_container_stats_channel, delay)
    %{state | container_stats_reconnect_timer: timer, container_stats_reconnect_delay: next_delay}
  end

  defp schedule_health_check(state) do
    state = cancel_health_check(state)

    interval =
      if state.telemetry_paused, do: @idle_health_check_interval, else: @health_check_interval

    timer = Process.send_after(self(), :health_check, interval)
    %{state | health_check_timer: timer}
  end

  defp cancel_health_check(state), do: cancel_timer(state, :health_check_timer, :health_check)

  defp cancel_timer(state, field, msg) do
    case Map.get(state, field) do
      nil ->
        state

      timer ->
        Process.cancel_timer(timer)

        receive do
          ^msg -> :ok
        after
          0 -> :ok
        end

        Map.put(state, field, nil)
    end
  end

  defp broadcast_status(source_id, status) do
    Phoenix.PubSub.broadcast(
      Caudata.PubSub,
      "servers",
      {:status_updated, source_id, status}
    )
  end

  defp broadcast_containers(source_id, containers) do
    Phoenix.PubSub.broadcast(
      Caudata.PubSub,
      "servers",
      {:containers_updated, source_id, containers}
    )
  end

  defp maybe_put(map, source, key) do
    if Map.has_key?(source, key), do: Map.put(map, key, Map.get(source, key)), else: map
  end

  defp clear_container_stats_fields(container) do
    Map.drop(container, [
      :cpu_text,
      :ram_text,
      :ram_bytes,
      :ram_limit_bytes,
      :net_rx_speed,
      :net_tx_speed
    ])
  end

  defp drop_container_stat_samples(state, container_id) do
    %{
      state
      | container_ctm_samples: drop_matching_samples(state.container_ctm_samples, container_id),
        container_net_samples: drop_matching_samples(state.container_net_samples, container_id)
    }
  end

  defp drop_matching_samples(nil, _container_id), do: %{}

  defp drop_matching_samples(samples, container_id) do
    Map.reject(samples, fn {sample_id, _sample} ->
      match_container_id?(container_id, sample_id)
    end)
  end

  defp sync_container_workers(state, new_containers) do
    # 1. Sort by category (Docker -> System services -> File logs), then alphabetically by name
    sorted_containers =
      Enum.sort(new_containers, fn c1, c2 ->
        cat1 = container_category(c1)
        cat2 = container_category(c2)

        cond do
          cat1 != cat2 ->
            cat1 < cat2

          true ->
            to_string(c1.name) <= to_string(c2.name)
        end
      end)

    # 2. Preserve cpu_text and ram_text from old containers if they exist.
    old_containers_map = Map.new(state.containers, fn c -> {c.id, c} end)

    sorted_containers =
      Enum.map(sorted_containers, fn new_c ->
        case Map.get(old_containers_map, new_c.id) do
          nil ->
            new_c

          old_c ->
            if Map.get(new_c, :state) == "running" do
              new_c
              |> maybe_put(old_c, :cpu_text)
              |> maybe_put(old_c, :ram_text)
              |> maybe_put(old_c, :ram_bytes)
              |> maybe_put(old_c, :ram_limit_bytes)
              |> maybe_put(old_c, :net_rx_speed)
              |> maybe_put(old_c, :net_tx_speed)
            else
              new_c
            end
        end
      end)

    new_ids = MapSet.new(Enum.map(sorted_containers, & &1.id))

    # Stop and remove workers for containers that no longer exist
    {remaining_pids, remaining_monitors} =
      Enum.reduce(state.container_pids, {%{}, state.container_monitors || %{}}, fn {id, pid},
                                                                                   {keep, mons} ->
        if MapSet.member?(new_ids, id) do
          {Map.put(keep, id, pid), mons}
        else
          mons = demonitor_container(mons, id)
          _ = Caudata.ServerSupervisor.stop_container_worker(pid)
          source_id = "#{state.profile.id}/#{id}"
          _ = Caudata.LogStore.delete_stream(source_id)
          {keep, mons}
        end
      end)

    # Start or update workers for new/existing containers
    {updated_pids, updated_monitors} =
      Enum.reduce(sorted_containers, {remaining_pids, remaining_monitors}, fn container,
                                                                              {acc, mons} ->
        case Map.fetch(acc, container.id) do
          {:ok, pid} ->
            if Process.alive?(pid) do
              Caudata.ContainerWorker.update_container_info(pid, container)
              {acc, mons}
            else
              mons = demonitor_container(mons, container.id)

              {:ok, new_pid} =
                Caudata.ServerSupervisor.start_container_worker(
                  state.profile.id,
                  container,
                  ssh_client: state.ssh_client,
                  password: Map.get(state.profile, :password),
                  pool: state.pool
                )

              mref = Process.monitor(new_pid)
              {Map.put(acc, container.id, new_pid), Map.put(mons, mref, container.id)}
            end

          :error ->
            {:ok, new_pid} =
              Caudata.ServerSupervisor.start_container_worker(
                state.profile.id,
                container,
                ssh_client: state.ssh_client,
                password: Map.get(state.profile, :password),
                pool: state.pool
              )

            mref = Process.monitor(new_pid)
            {Map.put(acc, container.id, new_pid), Map.put(mons, mref, container.id)}
        end
      end)

    running_ids =
      sorted_containers
      |> Enum.filter(&(Map.get(&1, :state) == "running"))
      |> Enum.map(& &1.id)

    prune_samples = fn samples ->
      Map.filter(samples || %{}, fn {sample_id, _sample} ->
        Enum.any?(running_ids, &match_container_id?(&1, sample_id))
      end)
    end

    broadcast_containers(state.profile.id, sorted_containers)

    %{
      state
      | containers: sorted_containers,
        container_pids: updated_pids,
        container_monitors: updated_monitors,
        container_ctm_samples: prune_samples.(state.container_ctm_samples),
        container_net_samples: prune_samples.(state.container_net_samples)
    }
  end

  defp demonitor_container(monitors, container_id) do
    case Enum.find(monitors, fn {_ref, cid} -> cid == container_id end) do
      {ref, _cid} ->
        Process.demonitor(ref, [:flush])
        Map.delete(monitors, ref)

      nil ->
        monitors
    end
  end

  defp container_category(container) do
    id_str = to_string(container.id)
    image = container.image

    cond do
      image == "file" or String.starts_with?(id_str, "file:") ->
        3

      image in ["systemd", "launchd"] or String.starts_with?(id_str, "systemd:") or
          String.starts_with?(id_str, "launchd:") ->
        2

      true ->
        1
    end
  end

  defp cancel_containers_broadcast_timer(state) do
    state = cancel_timer(state, :broadcast_timer, :flush_containers_broadcast)
    %{state | containers_dirty: false}
  end

  defp cancel_log_stream_timer(state),
    do: cancel_timer(state, :log_stream_timer, :start_log_streaming)

  defp do_start_log_streaming(state) do
    if is_nil(state.conn_ref) or is_nil(state.active_container_id) do
      state
    else
      case Map.fetch(state.container_pids, state.active_container_id) do
        {:ok, pid} ->
          # Enforce LRU max_active_streams even when ConnectionPool is active so browsing
          # across many containers does not leave unbounded remote `docker logs -f` streams open.
          target_status = Caudata.ContainerWorker.get_streaming_status(pid)

          if state.max_active_streams && not target_status.streaming? do
            active_streams =
              state.container_pids
              |> Enum.filter(fn {_id, c_pid} -> Process.alive?(c_pid) end)
              |> Enum.map(fn {id, c_pid} ->
                case Caudata.ContainerWorker.get_streaming_status(c_pid) do
                  %{streaming?: true, opened_at: opened_at} ->
                    {id, c_pid, opened_at}

                  _ ->
                    nil
                end
              end)
              |> Enum.reject(&is_nil/1)

            max_limit = state.max_active_streams

            if length(active_streams) >= max_limit do
              case Enum.min_by(
                     active_streams,
                     fn {_id, _c_pid, opened_at} -> opened_at end,
                     fn -> nil end
                   ) do
                nil ->
                  :ok

                {old_id, old_pid, _opened_at} ->
                  Logger.info(
                    "Max active channels (#{max_limit}) reached. Closing oldest channel for container #{old_id} to make room."
                  )

                  Caudata.ContainerWorker.stop_streaming_async(old_pid)
              end
            end
          end

          Caudata.ContainerWorker.start_streaming_async(pid, state.conn_ref)
          state

        :error ->
          state
      end
    end
  end

  defp close_container_stats_channel(state) do
    state = cancel_container_stats_reconnect_timer(state)

    if state.container_stats_channel_id && state.conn_ref do
      state.ssh_client.close_channel(state.conn_ref, state.container_stats_channel_id)
    end

    %{
      state
      | container_stats_channel_id: nil,
        container_stats_buffer: "",
        container_stats_mode: nil,
        container_stats_opened_at: nil,
        container_stats_last_exit_status: nil
    }
  end

  defp cancel_container_stats_timer(state),
    do: cancel_timer(state, :container_stats_timer, :start_container_stats)

  defp maybe_update_container_stats_stream(state) do
    state = cancel_container_stats_timer(state)

    if state.stats_debounce_delay == 0 do
      start_container_stats_streaming!(state)
    else
      timer = Process.send_after(self(), :start_container_stats, state.stats_debounce_delay)
      {:ok, %{state | container_stats_timer: timer}}
    end
  end

  defp match_container_id?(container_id, metric_id) do
    cond do
      metric_id == "" or is_nil(metric_id) or container_id == "" or is_nil(container_id) ->
        false

      to_string(container_id) == to_string(metric_id) ->
        true

      is_binary(container_id) and is_binary(metric_id) and
          ((String.length(metric_id) >= 12 and String.starts_with?(container_id, metric_id)) or
             (String.length(container_id) >= 12 and String.starts_with?(metric_id, container_id))) ->
        true

      true ->
        false
    end
  end

  defp docker_container?(nil), do: false

  defp docker_container?(id) do
    not String.starts_with?(id, "systemd:") and
      not String.starts_with?(id, "launchd:") and
      not String.starts_with?(id, "file:")
  end

  defp start_container_stats_streaming!(state) do
    if state.enable_metrics && state.conn_ref do
      cond do
        state.container_stats_mode == :batch && state.container_stats_channel_id ->
          # Batch collector already covers every running container; no need to
          # restart it on selection/list changes.
          {:ok, state}

        state.batch_stats_unsupported ->
          state = close_container_stats_channel(state)
          start_legacy_container_stats_streaming!(state)

        true ->
          state = close_container_stats_channel(state)

          case open_batch_stats_channel(state) do
            {:ok, state} ->
              {:ok, state}

            {:disconnect, state, reason} ->
              {:disconnect, state, reason}

            :error ->
              start_legacy_container_stats_streaming!(state)
          end
      end
    else
      {:ok, state}
    end
  end

  # Opens the single batch channel that streams cgroup stats for all running
  # containers (see Caudata.ContainerStats.batch_script/0). Falls back to the
  # legacy per-container `docker stats` collector when it cannot start.
  defp open_batch_stats_channel(state) do
    state = cancel_container_stats_reconnect_timer(state)

    case state.ssh_client.open_channel(state.conn_ref) do
      {:ok, stats_channel_id} ->
        enabled_services = Map.get(state.profile, :enabled_services) || []

        wrapped_cmd =
          Caudata.Shell.wrap_supervised_sudo(
            Caudata.ContainerStats.batch_script(enabled_services),
            state.profile.password
          )

        case state.ssh_client.exec(state.conn_ref, stats_channel_id, wrapped_cmd) do
          :ok ->
            Logger.info("Starting batch container stats collector for #{state.profile.id}...")

            {:ok,
             %{
               state
               | container_stats_channel_id: stats_channel_id,
                 container_stats_buffer: "",
                 container_stats_mode: :batch,
                 container_stats_opened_at: System.monotonic_time(:millisecond),
                 container_stats_last_exit_status: nil
             }}

          {:error, reason} ->
            Logger.warning("Failed to exec batch stats command: #{inspect(reason)}")
            state.ssh_client.close_channel(state.conn_ref, stats_channel_id)

            if Caudata.SSHClient.connection_fatal_error?(reason) do
              {:disconnect, state, "Failed to exec batch stats: #{inspect(reason)}"}
            else
              :error
            end
        end

      {:error, reason} ->
        Logger.warning("Failed to open channel for batch container stats: #{inspect(reason)}")

        if Caudata.SSHClient.connection_fatal_error?(reason) do
          {:disconnect, state, "Failed to open batch stats channel: #{inspect(reason)}"}
        else
          :error
        end
    end
  end

  # Legacy fallback: `docker stats` stream for the currently active container only.
  defp start_legacy_container_stats_streaming!(state) do
    state = cancel_container_stats_reconnect_timer(state)

    if state.conn_ref && docker_container?(state.active_container_id) &&
         Map.has_key?(state.container_pids, state.active_container_id) do
      Logger.info("Starting container stats collector for #{state.active_container_id}...")

      case state.ssh_client.open_channel(state.conn_ref) do
        {:ok, stats_channel_id} ->
          quoted_id = Caudata.Shell.quote_arg(state.active_container_id)

          cmd =
            "cid=#{quoted_id}; set -- $(docker inspect -f \"{{.State.Pid}} {{.HostConfig.NetworkMode}}\" \"$cid\" 2>/dev/null); cpid=$1; host_net=$2; h_ns=$(readlink /proc/1/ns/net 2>/dev/null || readlink /proc/$$/ns/net 2>/dev/null); prev_cpid=\"\"; diff_ns=0; docker stats --format \"{{.ID}} | {{.CPUPerc}} | {{.MemUsage}}\" \"$cid\" | while IFS= read -r line; do if [ -z \"$cpid\" ] || [ ! -d \"/proc/$cpid\" ]; then set -- $(docker inspect -f \"{{.State.Pid}} {{.HostConfig.NetworkMode}}\" \"$cid\" 2>/dev/null); cpid=$1; host_net=$2; fi; rx_tx=\"0 0\"; if [ \"$host_net\" != \"host\" ] && [ -n \"$cpid\" ] && [ \"$cpid\" -gt 0 ] 2>/dev/null && [ -f \"/proc/$cpid/net/dev\" ]; then if [ \"$cpid\" != \"$prev_cpid\" ]; then prev_cpid=\"$cpid\"; c_ns=$(readlink /proc/$cpid/ns/net 2>/dev/null); if [ -z \"$c_ns\" ] || [ -z \"$h_ns\" ] || [ \"$c_ns\" != \"$h_ns\" ]; then diff_ns=1; else diff_ns=0; fi; fi; if [ \"$diff_ns\" -eq 1 ]; then rx_tx=$(awk \"/:/ && \\$1 !~ /^(lo|docker|veth|br-)/ { sub(/.*:/, \\\"\\\"); rx += \\$1; tx += \\$9 } END { printf \\\"%.0f %.0f\\\\n\\\", rx, tx }\" \"/proc/$cpid/net/dev\" 2>/dev/null); fi; fi; echo \"CONTAINER_METRICS: $line | $rx_tx\"; done"

          wrapped_cmd = Caudata.Shell.wrap_supervised_sudo(cmd, state.profile.password)

          case state.ssh_client.exec(state.conn_ref, stats_channel_id, wrapped_cmd) do
            :ok ->
              {:ok,
               %{
                 state
                 | container_stats_channel_id: stats_channel_id,
                   container_stats_buffer: "",
                   container_stats_mode: :legacy,
                   container_stats_opened_at: System.monotonic_time(:millisecond),
                   container_stats_last_exit_status: nil
               }}

            {:error, reason} ->
              Logger.warning("Failed to exec container stats command: #{inspect(reason)}")
              state.ssh_client.close_channel(state.conn_ref, stats_channel_id)

              case maybe_fatal_disconnect(state, reason, "Failed to exec container stats") do
                {:ok, next_state} -> {:ok, schedule_container_stats_reconnect(next_state)}
                other -> other
              end
          end

        {:error, reason} ->
          Logger.warning("Failed to open channel for container stats: #{inspect(reason)}")

          case maybe_fatal_disconnect(state, reason, "Failed to open container stats channel") do
            {:ok, next_state} -> {:ok, schedule_container_stats_reconnect(next_state)}
            other -> other
          end
      end
    else
      {:ok, state}
    end
  end
end
