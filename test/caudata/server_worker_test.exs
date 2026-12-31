defmodule Caudata.ServerWorkerTest do
  use ExUnit.Case, async: false
  import Mox
  alias Caudata.Profile
  alias Caudata.ServerWorker
  alias Caudata.LogStore
  alias Caudata.SSHClient.Mock

  setup :verify_on_exit!

  setup do
    set_mox_global()
    stub(Mock, :adjust_window, fn _conn, _chan, _bytes -> :ok end)
    # No need to start PubSub or ServerRegistry because they are already booted globally
    # via the application supervision tree.
    :ok
  end

  test "successful connection and log streaming lifecycle" do
    profile =
      Profile.new(%{
        host_pattern: "test-server",
        host_name: "127.0.0.1",
        user: "test-user",
        port: 2222
      })

    test_pid = self()

    # Expect calls on Mock SSH Client
    Mock
    |> expect(:connect, fn "127.0.0.1",
                           2222,
                           [user: "test-user", identity_file: nil, password: nil] ->
      {:ok, :dummy_conn}
    end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    |> expect(:open_channel, fn :dummy_conn ->
      {:ok, :dummy_log_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_log_channel, cmd ->
      assert String.contains?(cmd, "docker logs")
      assert String.contains?(cmd, "container1")
      :ok
    end)
    |> expect(:close_channel, fn :dummy_conn, :dummy_log_channel ->
      :ok
    end)
    |> expect(:close, fn :dummy_conn ->
      :ok
    end)

    # Subscribe to status changes
    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")
    # Subscribe to log updates
    Phoenix.PubSub.subscribe(Caudata.PubSub, "logs:test-server/container1")

    # Start the worker
    {:ok, worker_pid} = start_supervised({ServerWorker, {profile, ssh_client: Mock}})

    # Wait for async connection setup to complete
    assert_receive :opened_list_channel, 1000

    # Simulate sending docker ps data chunk and closing the list channel
    send(
      worker_pid,
      {:ssh_cm, :dummy_conn,
       {:data, :dummy_list_channel, 0,
        "{\"ID\":\"container1\",\"Names\":\"test-container\",\"Image\":\"nginx\",\"Status\":\"Up\"}\n"}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    # Expect connected status broadcast
    assert_receive {:status_updated, "test-server", :connected}, 1000

    assert ServerWorker.get_status(worker_pid) == :connected

    assert ServerWorker.get_containers(worker_pid) == [
             %{id: "container1", name: "test-container", image: "nginx", status: "Up", state: ""}
           ]

    # Start streaming logs
    assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container1"})

    # Find the ContainerWorker pid
    {:ok, container_worker_pid} =
      Caudata.ServerSupervisor.lookup_container_worker("test-server", "container1")

    stream_pid = Caudata.ContainerWorker.get_stream_channel(container_worker_pid)

    # Simulate receiving incoming data chunk split across packets on the ContainerWorker
    send(
      stream_pid,
      {:ssh_cm, :dummy_conn, {:data, :dummy_log_channel, 0, "line 1\npart"}}
    )

    send(
      stream_pid,
      {:ssh_cm, :dummy_conn, {:data, :dummy_log_channel, 0, " 2\nline 3\n"}}
    )

    # Expect log updates and verify LogStore state
    assert_receive {:logs_updated, "test-server/container1", _}, 1000

    # Wait for the casts to complete in LogStore
    Process.sleep(50)

    # Read from global LogStore
    snapshot = LogStore.get_snapshot("test-server/container1")

    assert snapshot == [
             %{message: "line 1", stream: :stdout, timestamp: nil},
             %{message: "part 2", stream: :stdout, timestamp: nil},
             %{message: "line 3", stream: :stdout, timestamp: nil}
           ]

    # Terminate the process to verify cleanup and close
    stop_supervised(ServerWorker)
    assert_receive {:status_updated, "test-server", :disconnected}, 1000
  end

  test "reconnection behavior on channel close" do
    profile =
      Profile.new(%{
        host_pattern: "reconnect-server",
        host_name: "10.0.0.1",
        user: "root",
        port: 22
      })

    test_pid = self()

    # First attempt: connection succeeds, then docker ps channel closes, then log stream channel opens
    Mock
    # First connect
    |> expect(:connect, fn "10.0.0.1", 22, _ -> {:ok, :dummy_conn} end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel1)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Then log stream channel open
    |> expect(:open_channel, fn :dummy_conn -> {:ok, :dummy_log_channel} end)
    |> expect(:exec, fn :dummy_conn, :dummy_log_channel, cmd ->
      assert String.contains?(cmd, "docker logs")
      :ok
    end)
    # Reconnect attempt starts:
    |> expect(:connect, fn "10.0.0.1", 22, _ -> {:ok, :dummy_conn2} end)
    |> expect(:open_channel, fn :dummy_conn2 ->
      send(test_pid, :opened_list_channel2)
      {:ok, :dummy_list_channel2}
    end)
    |> expect(:exec, fn :dummy_conn2, :dummy_list_channel2, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Cleanup calls
    |> expect(:close_channel, fn :dummy_conn, :dummy_log_channel -> :ok end)
    |> expect(:close, fn :dummy_conn -> :ok end)
    |> expect(:close, fn :dummy_conn2 -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    # Start the worker
    {:ok, worker_pid} = start_supervised({ServerWorker, {profile, ssh_client: Mock}})

    # Wait for list channel open
    assert_receive :opened_list_channel1, 1000

    # Simulate container listing completion
    send(
      worker_pid,
      {:ssh_cm, :dummy_conn,
       {:data, :dummy_list_channel, 0, "{\"ID\":\"container1\",\"Names\":\"test-container\"}\n"}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    assert_receive {:status_updated, "reconnect-server", :connected}, 1000

    # Start streaming
    assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container1"})

    # Simulate connection close by SSH manager
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_conn}})

    # Expect worker to transition to :connecting status broadcast
    assert_receive {:status_updated, "reconnect-server", :connecting}, 1000

    # Wait for the reconnect connection to be established and the list channel to open
    assert_receive :opened_list_channel2, 2000

    # After reconnecting, it will first open the docker ps list channel again
    send(worker_pid, {:ssh_cm, :dummy_conn2, {:closed, :dummy_list_channel2}})
    assert_receive {:status_updated, "reconnect-server", :connected}, 2000

    stop_supervised(ServerWorker)
    assert_receive {:status_updated, "reconnect-server", :disconnected}, 1000
  end

  test "voluntary channel closure does not trigger reconnection" do
    profile =
      Profile.new(%{
        host_pattern: "toggle-logs-server",
        host_name: "10.0.0.9",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    # Initial connection sequence
    |> expect(:connect, fn "10.0.0.9", 22, _ -> {:ok, :dummy_conn} end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Refresh 1:
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel2)
      {:ok, :dummy_list_channel2}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel2, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Refresh 2 (closes channel 2, opens channel 3):
    |> expect(:close_channel, fn :dummy_conn, :dummy_list_channel2 ->
      send(test_pid, :closed_list_channel2)
      :ok
    end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel3)
      {:ok, :dummy_list_channel3}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel3, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Terminate:
    |> expect(:close_channel, fn :dummy_conn, :dummy_list_channel3 ->
      :ok
    end)
    |> expect(:close, fn :dummy_conn ->
      :ok
    end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    # Start the worker
    {:ok, worker_pid} = start_supervised({ServerWorker, {profile, ssh_client: Mock}})

    # Consume the initial connecting status
    assert_receive {:status_updated, "toggle-logs-server", :connecting}, 1000

    # Wait for list channel open
    assert_receive :opened_list_channel, 1000

    # Simulate container listing completion (closes list channel)
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    assert_receive {:status_updated, "toggle-logs-server", :connected}, 1000

    # Act: manually trigger refresh_containers, which opens list channel 2
    GenServer.cast(worker_pid, :refresh_containers)
    assert_receive :opened_list_channel2, 1000

    # Act: trigger refresh_containers AGAIN, which calls close_list_channel for :dummy_list_channel2
    GenServer.cast(worker_pid, :refresh_containers)
    assert_receive :closed_list_channel2, 1000
    assert_receive :opened_list_channel3, 1000

    # Send the {:closed, :dummy_list_channel2} message to simulate SSH closed message for the inactive channel
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel2}})

    # Assert that we DO NOT receive a transition to :connecting status
    refute_receive {:status_updated, "toggle-logs-server", :connecting}, 1000

    stop_supervised(ServerWorker)
    assert_receive {:status_updated, "toggle-logs-server", :disconnected}, 1000
  end

  test "reconnection resumes active container logs stream if container still exists" do
    profile =
      Profile.new(%{
        host_pattern: "reconnect-resume-server",
        host_name: "10.0.0.2",
        user: "root",
        port: 22
      })

    test_pid = self()

    # First attempt: connection succeeds, then docker ps channel closes, then log stream channel opens
    Mock
    # First connect
    |> expect(:connect, fn "10.0.0.2", 22, _ -> {:ok, :dummy_conn} end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel1)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Then log stream channel open
    |> expect(:open_channel, fn :dummy_conn -> {:ok, :dummy_log_channel} end)
    |> expect(:exec, fn :dummy_conn, :dummy_log_channel, cmd ->
      assert String.contains?(cmd, "docker logs")
      :ok
    end)
    # Reconnect attempt starts:
    |> expect(:connect, fn "10.0.0.2", 22, _ -> {:ok, :dummy_conn2} end)
    |> expect(:open_channel, fn :dummy_conn2 ->
      send(test_pid, :opened_list_channel2)
      {:ok, :dummy_list_channel2}
    end)
    |> expect(:exec, fn :dummy_conn2, :dummy_list_channel2, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Expect resuming log streaming on the new connection!
    |> expect(:open_channel, fn :dummy_conn2 ->
      send(test_pid, :resumed_log_channel)
      {:ok, :dummy_log_channel2}
    end)
    |> expect(:exec, fn :dummy_conn2, :dummy_log_channel2, cmd ->
      assert String.contains?(cmd, "docker logs")
      :ok
    end)
    # Cleanup calls
    |> expect(:close_channel, fn :dummy_conn, :dummy_log_channel -> :ok end)
    |> expect(:close_channel, fn :dummy_conn2, :dummy_log_channel2 -> :ok end)
    |> expect(:close, fn :dummy_conn -> :ok end)
    |> expect(:close, fn :dummy_conn2 -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    # Start the worker
    {:ok, worker_pid} = start_supervised({ServerWorker, {profile, ssh_client: Mock}})

    # Wait for list channel open
    assert_receive :opened_list_channel1, 1000

    # Simulate container listing completion
    send(
      worker_pid,
      {:ssh_cm, :dummy_conn,
       {:data, :dummy_list_channel, 0, "{\"ID\":\"container1\",\"Names\":\"test-container\"}\n"}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    assert_receive {:status_updated, "reconnect-resume-server", :connected}, 1000

    # Start streaming
    assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container1"})

    # Simulate connection close by SSH manager
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_conn}})

    # Expect worker to transition to :connecting status broadcast
    assert_receive {:status_updated, "reconnect-resume-server", :connecting}, 1000

    # Wait for the reconnect connection to be established and the list channel to open
    assert_receive :opened_list_channel2, 2000

    # Simulate docker ps output that STILL lists container1
    send(
      worker_pid,
      {:ssh_cm, :dummy_conn2,
       {:data, :dummy_list_channel2, 0, "{\"ID\":\"container1\",\"Names\":\"test-container\"}\n"}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn2, {:closed, :dummy_list_channel2}})

    # Verify that log streaming was resumed on the new connection
    assert_receive :resumed_log_channel, 1000
    assert_receive {:status_updated, "reconnect-resume-server", :connected}, 2000

    stop_supervised(ServerWorker)
    assert_receive {:status_updated, "reconnect-resume-server", :disconnected}, 1000
  end

  test "validate_path command flow" do
    profile =
      Profile.new(%{
        host_pattern: "validation-server",
        host_name: "10.0.0.3",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.3", 22, _ -> {:ok, :dummy_conn} end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Validation channel expectations
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :val_channel_opened)
      {:ok, :dummy_val_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_val_channel, cmd ->
      assert String.contains?(cmd, "/var/log/syslog")
      :ok
    end)
    |> expect(:close, fn :dummy_conn ->
      :ok
    end)

    {:ok, worker_pid} = start_supervised({ServerWorker, {profile, ssh_client: Mock}})

    # Complete initial connection
    assert_receive :opened_list_channel, 1000
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    # Now run validation
    task =
      Task.async(fn ->
        GenServer.call(worker_pid, {:validate_path, "/var/log/syslog"}, 1000)
      end)

    assert_receive :val_channel_opened, 1000

    # Simulate data chunk coming from SSH client for validation channel
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_val_channel, 0, "valid\n"}})
    # Simulate channel closure
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_val_channel}})

    # Assert validation returns :ok
    assert Task.await(task) == :ok

    stop_supervised(ServerWorker)
  end

  test "closes oldest channel when exceeding max_active_streams limit" do
    profile =
      Profile.new(%{
        host_pattern: "limit-test-server",
        host_name: "10.0.0.9",
        user: "root",
        port: 22
      })

    test_pid = self()

    # Stub connect
    Mock
    |> expect(:connect, fn "10.0.0.9", 22, _ -> {:ok, :dummy_conn} end)
    # 1. list channel
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)

    # 2. Expect 5 container log channels to be opened in order
    Enum.each(1..5, fn i ->
      ch_id = :"dummy_log_channel_#{i}"

      Mock
      |> expect(:open_channel, fn :dummy_conn -> {:ok, ch_id} end)
      |> expect(:exec, fn :dummy_conn, ^ch_id, _cmd -> :ok end)
    end)

    # 4. Expect closing of the oldest channel (dummy_log_channel_1) when container 6 starts streaming
    Mock
    |> expect(:close_channel, fn :dummy_conn, :dummy_log_channel_1 ->
      send(test_pid, :closed_container_1)
      :ok
    end)

    # Then opening channel for container 6
    Mock
    |> expect(:open_channel, fn :dummy_conn -> {:ok, :dummy_log_channel_6} end)
    |> expect(:exec, fn :dummy_conn, :dummy_log_channel_6, _cmd -> :ok end)

    # General stub for other close_channel calls during termination
    Mock
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, worker_pid} = start_supervised({ServerWorker, {profile, ssh_client: Mock}})

    # Complete initial connection and container discovery
    assert_receive :opened_list_channel, 1000

    containers_json =
      1..6
      |> Enum.map(fn i ->
        "{\"ID\":\"container#{i}\",\"Names\":\"test-container-#{i}\",\"Image\":\"nginx\",\"Status\":\"Up\"}"
      end)
      |> Enum.join("\n")
      |> Kernel.<>("\n")

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_list_channel, 0, containers_json}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    # Wait for status to become connected
    Process.sleep(100)

    # Start streaming logs for first 5 containers
    # Wait a bit between calls to guarantee monotonic time difference
    Enum.each(1..5, fn i ->
      assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container#{i}"})
      Process.sleep(10)
    end)

    # Verify container 1 is currently streaming
    {:ok, pid1} =
      Caudata.ServerSupervisor.lookup_container_worker("limit-test-server", "container1")

    assert %{streaming?: true} = Caudata.ContainerWorker.get_streaming_status(pid1)

    # Start streaming logs for container 6 - this should trigger closing container 1 logs
    assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container6"})

    # Check if container 1 logs were closed
    assert_receive :closed_container_1, 1000
    assert %{streaming?: false} = Caudata.ContainerWorker.get_streaming_status(pid1)

    stop_supervised(ServerWorker)
  end

  test "enforces default max_active_streams LRU eviction even when ConnectionPool is enabled" do
    profile =
      Profile.new(%{
        host_pattern: "pool-lru-server",
        host_name: "10.0.0.19",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, 1, fn "10.0.0.19", 22, _ -> {:ok, :control_conn} end)
    |> expect(:open_channel, fn :control_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :list_chan}
    end)
    |> expect(:exec, fn :control_conn, :list_chan, _cmd -> :ok end)

    Enum.each(1..6, fn i ->
      ch_id = :"pool_log_chan_#{i}"

      Mock
      |> expect(:open_channel, fn :control_conn -> {:ok, ch_id} end)
      |> expect(:exec, fn :control_conn, ^ch_id, _cmd -> :ok end)
    end)

    Mock
    |> expect(:close_channel, fn :control_conn, :pool_log_chan_2 ->
      send(test_pid, :closed_lru_container_2)
      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker, {profile, ssh_client: Mock, use_pool: true, max_channels_per_conn: 8}}
      )

    assert_receive :opened_list_channel, 1000

    containers_json =
      1..6
      |> Enum.map(fn i ->
        "{\"ID\":\"container#{i}\",\"Names\":\"pool-c-#{i}\",\"Image\":\"nginx\",\"Status\":\"Up\"}"
      end)
      |> Enum.join("\n")
      |> Kernel.<>("\n")

    send(worker_pid, {:ssh_cm, :control_conn, {:data, :list_chan, 0, containers_json}})
    send(worker_pid, {:ssh_cm, :control_conn, {:closed, :list_chan}})
    Process.sleep(100)

    Enum.each(1..5, fn i ->
      assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container#{i}"})
      Process.sleep(10)
    end)

    # Touch container1 so container2 becomes the least-recently-used stream
    assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container1"})
    Process.sleep(10)

    # Streaming container6 should evict container2 (LRU), not container1
    assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container6"})

    assert_receive :closed_lru_container_2, 1000

    {:ok, pid1} =
      Caudata.ServerSupervisor.lookup_container_worker("pool-lru-server", "container1")

    {:ok, pid2} =
      Caudata.ServerSupervisor.lookup_container_worker("pool-lru-server", "container2")

    assert %{streaming?: true} = Caudata.ContainerWorker.get_streaming_status(pid1)
    assert %{streaming?: false} = Caudata.ContainerWorker.get_streaming_status(pid2)

    stop_supervised(ServerWorker)
  end

  test "auto-reconnects logs stream when container is rebuilt (docker events)" do
    profile =
      Profile.new(%{
        host_pattern: "rebuild-server",
        host_name: "10.0.0.5",
        user: "root",
        port: 22
      })

    test_pid = self()

    # Mox expectations
    Mock
    |> expect(:connect, fn "10.0.0.5", 22, _ -> {:ok, :dummy_conn} end)
    # 1. Docker ps channel
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # 2. Docker events channel (opened after list channel closes)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_events_channel)
      {:ok, :dummy_events_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_events_channel, cmd ->
      assert String.contains?(cmd, "docker events")
      :ok
    end)
    # 3. Stream logs for container1 (initial)
    |> expect(:open_channel, fn :dummy_conn ->
      {:ok, :dummy_log_channel_1}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_log_channel_1, cmd ->
      assert String.contains?(cmd, "docker logs")
      :ok
    end)
    # 4. Refresh ps channel (the rebuild `start` event triggers a full refresh)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_refresh_channel)
      {:ok, :dummy_refresh_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_refresh_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # 5. Stream logs for container2 (resumed by the refresh's closed-list handler)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_log_channel_2)
      {:ok, :dummy_log_channel_2}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_log_channel_2, cmd ->
      assert String.contains?(cmd, "docker logs")
      :ok
    end)
    # 6. Cleanup calls
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    # Sub to PubSub
    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    # Start ServerWorker with enable_events: true
    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: true}})

    # Wait for connection setup to open list channel
    assert_receive :opened_list_channel, 1000

    # Bootstrap the container list
    send(
      worker_pid,
      {:ssh_cm, :dummy_conn,
       {:data, :dummy_list_channel, 0,
        "{\"ID\":\"container1\",\"Names\":\"test-container\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n"}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    assert_receive {:status_updated, "rebuild-server", :connected}, 1000
    assert_receive :opened_events_channel, 1000

    # Start streaming container1
    assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container1"})

    # Simulate container1 going down (die -> destroy)
    die_event =
      "{\"status\":\"die\",\"id\":\"container1\",\"Actor\":{\"Attributes\":{\"name\":\"test-container\"}}}\n"

    destroy_event =
      "{\"status\":\"destroy\",\"id\":\"container1\",\"Actor\":{\"Attributes\":{\"name\":\"test-container\"}}}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_events_channel, 0, die_event}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_events_channel, 0, destroy_event}})

    # Wait for status sync
    Process.sleep(50)

    # Now container2 starts (rebuilt). This triggers a full list refresh; the
    # refresh's closed-list handler resumes streaming for the new container id.
    start_event =
      "{\"status\":\"start\",\"id\":\"container2\",\"Actor\":{\"Attributes\":{\"name\":\"test-container\",\"image\":\"nginx\"}}}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_events_channel, 0, start_event}})

    # Feed the authoritative `docker ps` result (container2 replaces container1)
    assert_receive :opened_refresh_channel, 1000

    refresh_ps =
      "{\"ID\":\"container2\",\"Names\":\"test-container\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(
      worker_pid,
      {:ssh_cm, :dummy_conn, {:data, :dummy_refresh_channel, 0, refresh_ps}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_refresh_channel}})

    # We expect to receive :opened_log_channel_2 as it auto-reconnects logs stream
    assert_receive :opened_log_channel_2, 1000

    # Verify that the active container has been updated to container2 in ServerWorker
    assert ServerWorker.get_containers(worker_pid) |> Enum.find(&(&1.id == "container2"))

    stop_supervised(ServerWorker)
  end

  test "auto-reconnects logs stream when container stops and starts again with same ID (docker events)" do
    profile =
      Profile.new(%{
        host_pattern: "restart-server",
        host_name: "10.0.0.6",
        user: "root",
        port: 22
      })

    test_pid = self()

    # Mox expectations
    Mock
    |> expect(:connect, fn "10.0.0.6", 22, _ -> {:ok, :dummy_conn} end)
    # 1. Docker ps channel
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # 2. Docker events channel (opened after list channel closes)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_events_channel)
      {:ok, :dummy_events_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_events_channel, cmd ->
      assert String.contains?(cmd, "docker events")
      :ok
    end)
    # 3. Stream logs for container1 (initial)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_log_channel_1)
      {:ok, :dummy_log_channel_1}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_log_channel_1, cmd ->
      assert String.contains?(cmd, "docker logs")
      :ok
    end)
    # 4. Refresh ps channel (the `start` event triggers a full refresh)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_refresh_channel)
      {:ok, :dummy_refresh_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_refresh_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # 5. Stream logs for container1 (resumed by the refresh's closed-list handler)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_log_channel_1_again)
      {:ok, :dummy_log_channel_1_again}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_log_channel_1_again, cmd ->
      assert String.contains?(cmd, "docker logs")
      :ok
    end)
    # 6. Cleanup calls
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    # Sub to PubSub
    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    # Start ServerWorker with enable_events: true
    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: true}})

    # Wait for connection setup to open list channel
    assert_receive :opened_list_channel, 1000

    # Bootstrap the container list
    send(
      worker_pid,
      {:ssh_cm, :dummy_conn,
       {:data, :dummy_list_channel, 0,
        "{\"ID\":\"container1\",\"Names\":\"test-container\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n"}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    assert_receive {:status_updated, "restart-server", :connected}, 1000
    assert_receive :opened_events_channel, 1000

    # Start streaming container1
    assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container1"})
    assert_receive :opened_log_channel_1, 1000

    # Simulate container1 stopping (die only, ID remains container1)
    die_event =
      "{\"status\":\"die\",\"id\":\"container1\",\"Actor\":{\"Attributes\":{\"name\":\"test-container\"}}}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_events_channel, 0, die_event}})

    # Wait for status sync
    Process.sleep(50)

    # Verify container is marked exited
    assert ServerWorker.get_containers(worker_pid)
           |> Enum.find(&(&1.id == "container1" && &1.status == "Exited"))

    # Now container1 starts again (restart). This triggers a full list refresh;
    # the refresh's closed-list handler resumes streaming for container1.
    start_event =
      "{\"status\":\"start\",\"id\":\"container1\",\"Actor\":{\"Attributes\":{\"name\":\"test-container\",\"image\":\"nginx\"}}}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_events_channel, 0, start_event}})

    # Feed the authoritative `docker ps` result (container1 back to running)
    assert_receive :opened_refresh_channel, 1000

    refresh_ps =
      "{\"ID\":\"container1\",\"Names\":\"test-container\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(
      worker_pid,
      {:ssh_cm, :dummy_conn, {:data, :dummy_refresh_channel, 0, refresh_ps}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_refresh_channel}})

    # We expect to receive :opened_log_channel_1_again as it auto-reconnects logs stream
    assert_receive :opened_log_channel_1_again, 1000

    # Verify that the active container status is back to running
    assert ServerWorker.get_containers(worker_pid)
           |> Enum.find(&(&1.id == "container1" && &1.status == "Up"))

    stop_supervised(ServerWorker)
  end

  test "preserves container ordering and custom logs position during rebuild and new additions" do
    profile =
      Profile.new(%{
        id: "order-test-server",
        host_pattern: "order-server",
        host_name: "10.0.0.10",
        user: "root",
        port: 22,
        custom_logs: ["/var/log/app.log"]
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.10", 22, _ -> {:ok, :dummy_conn} end)
    # Docker ps channel (initial discovery)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Docker events channel
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_events_channel)
      {:ok, :dummy_events_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_events_channel, cmd ->
      assert String.contains?(cmd, "docker events")
      :ok
    end)
    # Refresh ps channel (triggered by the rebuild `start` event)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_refresh_channel_1)
      {:ok, :dummy_refresh_channel_1}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_refresh_channel_1, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Refresh ps channel (triggered by the new-container `start` event)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_refresh_channel_2)
      {:ok, :dummy_refresh_channel_2}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_refresh_channel_2, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    # Subscribe to status changes
    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    # Start the worker with the Mock client and enable_events
    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: true}})

    assert_receive :opened_list_channel, 1000

    # 1. Bootstrap: send two docker containers
    containers_json =
      "{\"ID\":\"c1\",\"Names\":\"web-container\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n" <>
        "{\"ID\":\"c2\",\"Names\":\"db-container\",\"Image\":\"postgres\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(
      worker_pid,
      {:ssh_cm, :dummy_conn, {:data, :dummy_list_channel, 0, containers_json}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    assert_receive {:status_updated, "order-test-server", :connected}, 1000
    assert_receive :opened_events_channel, 1000

    # Verify initial containers list: sorted alphabetically (db-container, web-container), then file logs
    initial_conts = ServerWorker.get_containers(worker_pid)
    assert length(initial_conts) == 3
    assert Enum.at(initial_conts, 0).id == "c2"
    assert Enum.at(initial_conts, 0).name == "db-container"
    assert Enum.at(initial_conts, 1).id == "c1"
    assert Enum.at(initial_conts, 1).name == "web-container"
    assert Enum.at(initial_conts, 2).id == "file:/var/log/app.log"
    assert Enum.at(initial_conts, 2).name == "/var/log/app.log"

    # 2. Simulate rebuilding: c1 (web-container) dies and is destroyed
    die_event =
      "{\"status\":\"die\",\"id\":\"c1\",\"Actor\":{\"Attributes\":{\"name\":\"web-container\"}}}\n"

    destroy_event =
      "{\"status\":\"destroy\",\"id\":\"c1\",\"Actor\":{\"Attributes\":{\"name\":\"web-container\"}}}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_events_channel, 0, die_event}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_events_channel, 0, destroy_event}})

    Process.sleep(50)

    # Rebuilt container start: web-container gets new ID c3. This triggers a
    # full list refresh, so we feed back the authoritative `docker ps` output.
    start_event =
      "{\"status\":\"start\",\"id\":\"c3\",\"Actor\":{\"Attributes\":{\"name\":\"web-container\",\"image\":\"nginx\"}}}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_events_channel, 0, start_event}})

    assert_receive :opened_refresh_channel_1, 1000

    rebuilt_ps =
      "{\"ID\":\"c3\",\"Names\":\"web-container\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n" <>
        "{\"ID\":\"c2\",\"Names\":\"db-container\",\"Image\":\"postgres\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(
      worker_pid,
      {:ssh_cm, :dummy_conn, {:data, :dummy_refresh_channel_1, 0, rebuilt_ps}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_refresh_channel_1}})

    Process.sleep(50)

    # Verify that the order is sorted alphabetically: db-container (c2) at Index 0, web-container (now c3) at Index 1, and log file at Index 2
    rebuilt_conts = ServerWorker.get_containers(worker_pid)
    assert length(rebuilt_conts) == 3
    assert Enum.at(rebuilt_conts, 0).id == "c2"
    assert Enum.at(rebuilt_conts, 0).name == "db-container"
    assert Enum.at(rebuilt_conts, 1).id == "c3"
    assert Enum.at(rebuilt_conts, 1).name == "web-container"
    assert Enum.at(rebuilt_conts, 2).id == "file:/var/log/app.log"

    # 3. Add a new container: mail-container (c4) starts. Again triggers a refresh.
    new_start_event =
      "{\"status\":\"start\",\"id\":\"c4\",\"Actor\":{\"Attributes\":{\"name\":\"mail-container\",\"image\":\"mail\"}}}\n"

    send(
      worker_pid,
      {:ssh_cm, :dummy_conn, {:data, :dummy_events_channel, 0, new_start_event}}
    )

    assert_receive :opened_refresh_channel_2, 1000

    final_ps =
      rebuilt_ps <>
        "{\"ID\":\"c4\",\"Names\":\"mail-container\",\"Image\":\"mail\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(
      worker_pid,
      {:ssh_cm, :dummy_conn, {:data, :dummy_refresh_channel_2, 0, final_ps}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_refresh_channel_2}})

    Process.sleep(50)

    # Verify that the containers are sorted alphabetically: db-container, mail-container, web-container, and custom log file at the bottom
    final_conts = ServerWorker.get_containers(worker_pid)
    assert length(final_conts) == 4
    assert Enum.at(final_conts, 0).name == "db-container"
    assert Enum.at(final_conts, 1).name == "mail-container"
    assert Enum.at(final_conts, 1).id == "c4"
    assert Enum.at(final_conts, 2).name == "web-container"
    assert Enum.at(final_conts, 2).id == "c3"
    assert Enum.at(final_conts, 3).id == "file:/var/log/app.log"

    stop_supervised(ServerWorker)
  end

  test "refreshing containers does not inject nil cpu_text/ram_text" do
    # Regression: sync_container_workers preserved cpu_text/ram_text via
    # Map.put(:cpu_text, Map.get(old_c, :cpu_text)), which injects `cpu_text: nil`
    # (key present, value nil) when the old container had no metrics yet. That
    # nil then crashed the info pane (Span.new/2 rejects nil) after every rebuild.
    profile =
      Profile.new(%{
        id: "metrics-regression-server",
        host_pattern: "metrics-regression",
        host_name: "10.0.0.20",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.20", 22, _ -> {:ok, :dummy_conn} end)
    # Initial docker ps channel
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    # Docker events channel
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_events_channel)
      {:ok, :dummy_events_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_events_channel, cmd ->
      assert String.contains?(cmd, "docker events")
      :ok
    end)
    # Refresh ps channel (triggered by the rebuild `start` event)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_refresh_channel)
      {:ok, :dummy_refresh_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_refresh_channel, cmd ->
      assert String.contains?(cmd, "docker ps")
      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: true}})

    assert_receive :opened_list_channel, 1000

    # Bootstrap with a single container (no metrics, so no cpu_text/ram_text yet)
    bootstrap_ps =
      "{\"ID\":\"c1\",\"Names\":\"web\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_list_channel, 0, bootstrap_ps}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    assert_receive {:status_updated, "metrics-regression-server", :connected}, 1000
    assert_receive :opened_events_channel, 1000

    [initial] = ServerWorker.get_containers(worker_pid)
    refute Map.has_key?(initial, :cpu_text)
    refute Map.has_key?(initial, :ram_text)
    refute Map.has_key?(initial, :net_rx_speed)

    # A start event triggers a full refresh. Feed back the same container.
    start_event =
      "{\"status\":\"start\",\"id\":\"c1\",\"Actor\":{\"Attributes\":{\"name\":\"web\",\"image\":\"nginx\"}}}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_events_channel, 0, start_event}})
    assert_receive :opened_refresh_channel, 1000

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_refresh_channel, 0, bootstrap_ps}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_refresh_channel}})

    Process.sleep(50)

    # After the refresh, cpu_text/ram_text/net_rx_speed must NOT be injected as nil keys.
    [refreshed] = ServerWorker.get_containers(worker_pid)

    refute Map.has_key?(refreshed, :cpu_text),
           "refresh must not inject cpu_text: nil (crashes the info pane)"

    refute Map.has_key?(refreshed, :ram_text),
           "refresh must not inject ram_text: nil (crashes the info pane)"

    refute Map.has_key?(refreshed, :net_rx_speed),
           "refresh must not inject net_rx_speed: nil (crashes the info pane)"

    stop_supervised(ServerWorker)
  end

  test "macOS/Linux metrics line parsing and broadcasting" do
    profile =
      Profile.new(%{
        id: "metrics-test-server",
        host_pattern: "metrics-test",
        host_name: "10.0.0.30",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.30", 22, _ -> {:ok, :dummy_conn} end)
    # Container list channel
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, _cmd ->
      :ok
    end)
    # Metrics channel
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_metrics_channel)
      {:ok, :dummy_metrics_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_metrics_channel, cmd ->
      assert String.contains?(cmd, "METRICS:")
      assert String.contains?(cmd, "is_darwin")
      :ok
    end)
    # The batch container-stats collector opens its own channel right after the
    # metrics one (stats_debounce_delay defaults to 0 in tests); fail it so no
    # stats stream interferes with the metrics assertions below.
    |> stub(:open_channel, fn :dummy_conn -> {:ok, :dummy_batch_channel} end)
    |> stub(:exec, fn :dummy_conn, :dummy_batch_channel, cmd ->
      if String.contains?(cmd, "caudata-batch-stats") do
        {:error, :batch_disabled_in_test}
      else
        :ok
      end
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker, {profile, ssh_client: Mock, enable_metrics: true, enable_events: false}}
      )

    assert_receive :opened_list_channel, 1000
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    assert_receive :opened_metrics_channel, 1000

    metrics_data = "METRICS: 15 50 8388608 4194304 104857600 20971520 20 120 45\n"

    send(
      worker_pid,
      {:ssh_cm, :dummy_conn, {:data, :dummy_metrics_channel, 0, metrics_data}}
    )

    expected_metrics = {15, 50, 4.0, 8.0, 20, 20.0, 100, 120, 45}

    assert_receive {:metrics_updated, "metrics-test-server", ^expected_metrics}, 1000

    stop_supervised(ServerWorker)
  end

  test "successful discovery of systemd and launchd services" do
    profile =
      Profile.new(%{
        host_pattern: "service-test-server",
        host_name: "127.0.0.1",
        user: "test-user",
        port: 2222
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "127.0.0.1", 2222, _ -> {:ok, :dummy_conn} end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, _cmd -> :ok end)
    |> expect(:close, fn :dummy_conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker, {profile, ssh_client: Mock, enable_metrics: false, enable_events: false}}
      )

    assert_receive :opened_list_channel, 1000

    # Simulate discovery output chunk
    chunk = """
    ===DOCKER===
    {"ID":"container1","Names":"test-container","Image":"nginx","Status":"Up"}
    ===OS===
    Linux
    ===SYSTEMD===
    nginx.service loaded active running nginx server
    ssh.service loaded active running ssh daemon
    ===LAUNCHD===
    - 0 com.apple.Finder
    """

    send(
      worker_pid,
      {:ssh_cm, :dummy_conn, {:data, :dummy_list_channel, 0, chunk}}
    )

    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    assert_receive {:status_updated, "service-test-server", :connected}, 1000

    containers = ServerWorker.get_containers(worker_pid)

    # Check that it parsed both docker containers and systemd/launchd services
    assert Enum.any?(containers, &(&1.id == "container1" && &1.image == "nginx"))
    assert Enum.any?(containers, &(&1.id == "systemd:nginx.service" && &1.image == "systemd"))
    assert Enum.any?(containers, &(&1.id == "systemd:ssh.service" && &1.image == "systemd"))
    assert Enum.any?(containers, &(&1.id == "launchd:com.apple.Finder" && &1.image == "launchd"))

    # Verify sorting order: Docker containers first, then services
    assert length(containers) == 4
    assert Enum.at(containers, 0).id == "container1"
    assert Enum.at(containers, 1).id == "launchd:com.apple.Finder"
    assert Enum.at(containers, 2).id == "systemd:nginx.service"
    assert Enum.at(containers, 3).id == "systemd:ssh.service"

    stop_supervised(ServerWorker)
  end

  test "container-specific stats streaming, parsing, and debouncing" do
    profile =
      Profile.new(%{
        id: "container-stats-test-server",
        host_pattern: "stats-test",
        host_name: "10.0.0.40",
        user: "root",
        port: 22
      })

    test_pid = self()
    {:ok, counter_pid} = Agent.start_link(fn -> 0 end)

    # Mox expectations
    Mock
    |> expect(:connect, fn "10.0.0.40", 22, _ -> {:ok, :dummy_conn} end)
    |> stub(:open_channel, fn :dummy_conn ->
      channel =
        Agent.get_and_update(counter_pid, fn count ->
          channel =
            case count do
              0 -> :dummy_list_channel
              1 -> :dummy_metrics_channel
              2 -> :dummy_log_channel
              3 -> :dummy_stats_channel
              _ -> :dummy_other_channel
            end

          {channel, count + 1}
        end)

      {:ok, channel}
    end)
    |> stub(:exec, fn :dummy_conn, _chan_id, cmd ->
      cond do
        # The batch cgroup collector contains "docker ps"; fail it so these
        # tests exercise the legacy `docker stats` fallback path.
        String.contains?(cmd, "caudata-batch-stats") ->
          {:error, :batch_disabled_in_test}

        String.contains?(cmd, "docker ps") ->
          send(test_pid, :opened_list_channel)
          :ok

        String.contains?(cmd, "docker stats") ->
          send(test_pid, :opened_stats_channel)
          :ok

        String.contains?(cmd, "METRICS:") ->
          send(test_pid, :opened_metrics_channel)
          :ok

        String.contains?(cmd, "docker logs") ->
          send(test_pid, :opened_log_channel)
          :ok

        true ->
          :ok
      end
    end)
    # Cleanup stubs
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    # Start worker with enable_metrics: true, and custom debounce delays for test
    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock,
          enable_metrics: true,
          enable_events: false,
          log_debounce_delay: 300,
          stats_debounce_delay: 300}}
      )

    assert_receive :opened_list_channel, 1000

    # Bootstrap the container list with 1 container
    bootstrap_ps =
      "{\"ID\":\"container1\",\"Names\":\"web\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_list_channel, 0, bootstrap_ps}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_list_channel}})

    assert_receive {:status_updated, "container-stats-test-server", :connected}, 1000
    assert_receive :opened_metrics_channel, 1000
    assert_receive {:containers_updated, "container-stats-test-server", _}, 1000

    # Initially stats_channel should NOT be opened since no active container is set
    refute_receive :opened_stats_channel, 200

    # Select container1
    assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container1"})

    # Wait for debounce timer (300ms) to fire and open the stats channel
    assert_receive :opened_stats_channel, 1000

    # Get the actual stats channel ID from the worker state
    worker_state = :sys.get_state(worker_pid)
    stats_channel = worker_state.container_stats_channel_id

    # Send container stats data chunk via stats channel (4-field format: id | cpu | mem | rx tx)
    stats_data = "CONTAINER_METRICS: container1 | 25.5% | 512MiB / 4GiB | 1000000 500000\n"

    send(
      worker_pid,
      {:ssh_cm, :dummy_conn, {:data, stats_channel, 0, stats_data}}
    )

    # Verify that containers updated message is broadcast and container is updated in ServerWorker
    assert_receive {:containers_updated, "container-stats-test-server", updated_containers}, 1000
    c1 = Enum.find(updated_containers, &(&1.id == "container1"))
    assert c1.cpu_text == "25.5%"
    assert c1.ram_text == "512MiB / 4GiB"
    assert c1.net_rx_speed == 0
    assert c1.net_tx_speed == 0

    # Send second data chunk with increased byte stats
    Process.sleep(100)
    stats_data_2 = "CONTAINER_METRICS: container1 | 26.0% | 512MiB / 4GiB | 2500000 1000000\n"

    send(
      worker_pid,
      {:ssh_cm, :dummy_conn, {:data, stats_channel, 0, stats_data_2}}
    )

    assert_receive {:containers_updated, "container-stats-test-server", updated_containers_2},
                   1000

    c1_2 = Enum.find(updated_containers_2, &(&1.id == "container1"))
    assert c1_2.net_rx_speed > 0
    assert c1_2.net_tx_speed > 0

    stop_supervised(ServerWorker)
  end

  test "container stats does not misattribute metrics to other containers with prefix collision or empty ID" do
    profile =
      Profile.new(%{
        "id" => "stats-isolation-server",
        "host_name" => "10.0.0.41",
        "host_pattern" => "stats-isolation-server",
        "port" => 22,
        "user" => "root"
      })

    test_pid = self()

    dummy_list_channel = :chan_list
    dummy_stats_channel = :chan_stats

    Mock
    |> expect(:connect, fn "10.0.0.41", 22, _opts -> {:ok, :dummy_conn} end)
    |> expect(:open_channel, fn :dummy_conn -> {:ok, dummy_list_channel} end)
    |> stub(:open_channel, fn :dummy_conn -> {:ok, dummy_stats_channel} end)
    |> stub(:exec, fn :dummy_conn, _chan_id, cmd ->
      cond do
        # The batch cgroup collector contains "docker ps"; fail it so this
        # test exercises the legacy `docker stats` fallback path.
        String.contains?(cmd, "caudata-batch-stats") ->
          {:error, :batch_disabled_in_test}

        String.contains?(cmd, "docker ps") ->
          send(test_pid, :opened_list_channel)
          :ok

        String.contains?(cmd, "docker stats") ->
          send(test_pid, :opened_stats_channel)
          :ok

        true ->
          :ok
      end
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock,
          enable_metrics: true,
          list_debounce_delay: 0,
          log_debounce_delay: 0,
          stats_debounce_delay: 0}}
      )

    assert_receive :opened_list_channel, 1000

    # 3 containers: container1, container10 (shares prefix!), and a 64-char sha container
    full_sha = "abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890"

    bootstrap_ps =
      "{\"ID\":\"container1\",\"Names\":\"app1\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n" <>
        "{\"ID\":\"container10\",\"Names\":\"app10\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n" <>
        "{\"ID\":\"#{full_sha}\",\"Names\":\"sha_app\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, dummy_list_channel, 0, bootstrap_ps}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, dummy_list_channel}})

    assert_receive {:containers_updated, "stats-isolation-server", _}, 1000

    # Select container1
    assert :ok = GenServer.call(worker_pid, {:stream_container_logs, "container1"})
    assert_receive :opened_stats_channel, 1000

    # Send container stats for container1
    stats_data = "CONTAINER_METRICS: container1 | 15.0% | 100MiB / 1GiB | 50000 20000\n"
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, dummy_stats_channel, 0, stats_data}})

    assert_receive {:containers_updated, "stats-isolation-server", updated}, 1000

    c1 = Enum.find(updated, &(&1.id == "container1"))
    c10 = Enum.find(updated, &(&1.id == "container10"))
    c_sha = Enum.find(updated, &(&1.id == full_sha))

    assert c1.cpu_text == "15.0%"
    assert c1.ram_text == "100MiB / 1GiB"
    # container10 must NOT have received container1's metrics!
    refute Map.has_key?(c10, :cpu_text)
    refute Map.has_key?(c10, :net_rx_speed)
    refute Map.has_key?(c_sha, :cpu_text)

    # Empty container ID must be ignored and not update any container
    empty_stats = "CONTAINER_METRICS:  | 99.0% | 999MiB / 1GiB | 99999 99999\n"
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, dummy_stats_channel, 0, empty_stats}})
    refute_receive {:containers_updated, "stats-isolation-server", _}, 200

    # 12-char short ID matching 64-char full container ID
    short_sha = String.slice(full_sha, 0, 12)
    sha_stats = "CONTAINER_METRICS: #{short_sha} | 42.0% | 200MiB / 2GiB | 12345 67890\n"
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, dummy_stats_channel, 0, sha_stats}})

    assert_receive {:containers_updated, "stats-isolation-server", updated_2}, 1000
    sha_container = Enum.find(updated_2, &(&1.id == full_sha))
    assert sha_container.cpu_text == "42.0%"

    stop_supervised(ServerWorker)
  end

  test "batch cgroup stats stream updates all running containers with deltas" do
    profile =
      Profile.new(%{
        "id" => "batch-stats-server",
        "host_name" => "10.0.0.50",
        "host_pattern" => "batch-stats",
        "port" => 22,
        "user" => "root"
      })

    test_pid = self()
    full_id1 = String.duplicate("1", 64)
    full_id2 = String.duplicate("2", 64)

    Mock
    |> expect(:connect, fn "10.0.0.50", 22, _opts -> {:ok, :dummy_conn} end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :chan_list}
    end)
    |> expect(:exec, fn :dummy_conn, :chan_list, _cmd -> :ok end)
    |> stub(:open_channel, fn :dummy_conn -> {:ok, :chan_extra} end)
    |> stub(:exec, fn :dummy_conn, chan_id, cmd ->
      cond do
        String.contains?(cmd, "caudata-batch-stats") ->
          send(test_pid, {:batch_chan, chan_id})
          :ok

        String.contains?(cmd, "METRICS:") ->
          send(test_pid, :opened_metrics_channel)
          :ok

        true ->
          :ok
      end
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock,
          enable_metrics: true,
          enable_events: false,
          list_debounce_delay: 0,
          log_debounce_delay: 0,
          stats_debounce_delay: 0}}
      )

    assert_receive :opened_list_channel, 1000

    bootstrap_ps =
      "{\"ID\":\"#{full_id1}\",\"Names\":\"app1\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n" <>
        "{\"ID\":\"#{full_id2}\",\"Names\":\"app2\",\"Image\":\"redis\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :chan_list, 0, bootstrap_ps}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :chan_list}})

    assert_receive {:containers_updated, "batch-stats-server", _}, 1000
    assert_receive {:batch_chan, batch_chan}, 1000

    # Cycle 1: raw counters only (CPU needs a previous sample; HDR sets the env)
    cycle1 =
      "CTM_HDR: 8388608 4\n" <>
        "CTM: #{full_id1} 101 1000 104857600 10485760 1000000 0 1000 2000\n" <>
        "CTM: #{full_id2} 102 1000 209715200 0 0 0 0 0\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, batch_chan, 0, cycle1}})

    assert_receive {:containers_updated, "batch-stats-server", containers_1}, 1000

    c1 = Enum.find(containers_1, &(&1.id == full_id1))
    c2 = Enum.find(containers_1, &(&1.id == full_id2))

    # Working set = usage - cache (docker stats semantics), limit = host total
    assert c1.ram_bytes == 94_371_840
    assert c1.ram_text == "90MiB / 8GiB"
    assert c1.cpu_text == "--"
    assert c1.net_rx_speed == 0

    assert c2.ram_bytes == 209_715_200
    assert c2.ram_text == "200MiB / 8GiB"

    # Cycle 2: deltas produce CPU % (1 full core = 100% regardless of ncpu) and net rates
    cycle2 = "CTM: #{full_id1} 101 4000 104857600 10485760 4000000 0 1003000 2000\n"
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, batch_chan, 0, cycle2}})

    assert_receive {:containers_updated, "batch-stats-server", containers_2}, 1000

    c1_2 = Enum.find(containers_2, &(&1.id == full_id1))
    # 3s CPU over 3s wall on 4 cores => 100% (1 core saturated, docker stats semantics)
    assert c1_2.cpu_text == "100.00%"
    # 1_002_000 bytes over 3s => 334_000 B/s
    assert c1_2.net_rx_speed == 334_000
    assert c1_2.net_tx_speed == 0

    # Cycle 3: 12s CPU over 3s wall on 4 cores => 400%, with ongoing rx traffic
    cycle3 = "CTM: #{full_id1} 101 7000 104857600 10485760 16000000 0 2003000 2000\n"
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, batch_chan, 0, cycle3}})

    assert_receive {:containers_updated, "batch-stats-server", containers_3}, 1000
    c1_3 = Enum.find(containers_3, &(&1.id == full_id1))
    assert c1_3.cpu_text == "400.00%"
    assert c1_3.net_rx_speed == 333_333

    # Non-advancing timestamp (reboot/duplicate/uptime failure) re-baselines without spikes
    cycle_reset = "CTM: #{full_id1} 101 7000 104857600 10485760 19000000 0 3003000 5000\n"
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, batch_chan, 0, cycle_reset}})

    assert_receive {:containers_updated, "batch-stats-server", containers_4}, 1000
    c1_4 = Enum.find(containers_4, &(&1.id == full_id1))
    assert c1_4.cpu_text == "400.00%"
    assert c1_4.net_rx_speed == 0
    assert c1_4.net_tx_speed == 0

    stop_supervised(ServerWorker)
  end

  test "batch stats clears short-ID samples on full-ID die event, drops stale stats on exited refresh, and resets on disconnect" do
    profile =
      Profile.new(%{
        "id" => "batch-lifecycle-server",
        "host_name" => "10.0.0.51",
        "host_pattern" => "batch-lifecycle",
        "port" => 22,
        "user" => "root"
      })

    test_pid = self()
    full_id = String.duplicate("a", 64)
    short_id = String.slice(full_id, 0, 12)
    full_id2 = String.duplicate("b", 64)
    short_id2 = String.slice(full_id2, 0, 12)

    Mock
    |> stub(:connect, fn "10.0.0.51", 22, _opts -> {:ok, :dummy_conn} end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :chan_list}
    end)
    |> stub(:open_channel, fn :dummy_conn -> {:ok, make_ref()} end)
    |> stub(:exec, fn :dummy_conn, chan_id, cmd ->
      cond do
        String.contains?(cmd, "caudata-batch-stats") ->
          send(test_pid, {:batch_chan, chan_id})
          :ok

        String.contains?(cmd, "docker events") ->
          send(test_pid, {:events_chan, chan_id})
          :ok

        String.contains?(cmd, "docker ps") and chan_id != :chan_list ->
          send(test_pid, {:list_chan, chan_id})
          :ok

        true ->
          :ok
      end
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock,
          enable_metrics: true,
          enable_events: true,
          list_debounce_delay: 0,
          log_debounce_delay: 0,
          stats_debounce_delay: 0}}
      )

    assert_receive :opened_list_channel, 1000

    running_ps =
      "{\"ID\":\"#{full_id}\",\"Names\":\"api\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n" <>
        "{\"ID\":\"#{full_id2}\",\"Names\":\"worker\",\"Image\":\"alpine\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :chan_list, 0, running_ps}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :chan_list}})

    assert_receive {:containers_updated, "batch-lifecycle-server", _}, 1000
    assert_receive {:events_chan, events_chan}, 1000
    assert_receive {:batch_chan, batch_chan}, 1000

    # Feed samples keyed by 12-char short IDs for both running containers
    samples =
      "CTM_HDR: 8388608 4\n" <>
        "CTM: #{short_id} 101 1000 104857600 0 1000000 0 1000 2000\n" <>
        "CTM: #{short_id2} 102 1000 52428800 0 500000 0 0 0\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, batch_chan, 0, samples}})
    assert_receive {:containers_updated, "batch-lifecycle-server", live_containers}, 1000
    assert Enum.find(live_containers, &(&1.id == full_id)).ram_bytes == 104_857_600
    assert Enum.find(live_containers, &(&1.id == full_id2)).ram_bytes == 52_428_800

    # docker events emits 64-char full ID: must drop short-ID sample and stats keys
    die_event =
      "{\"status\":\"die\",\"id\":\"#{full_id}\",\"Actor\":{\"Attributes\":{\"name\":\"api\",\"image\":\"nginx\"}}}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, events_chan, 0, die_event}})
    assert_receive {:containers_updated, "batch-lifecycle-server", after_die}, 1000
    c_dead = Enum.find(after_die, &(&1.id == full_id))
    refute Map.has_key?(c_dead, :cpu_text)
    refute Map.has_key?(c_dead, :ram_bytes)
    refute Map.has_key?(:sys.get_state(worker_pid).container_ctm_samples, short_id)

    # Late/in-flight CTM sample arriving after die must be ignored (no resurrection)
    late_sample = "CTM: #{short_id} 101 2000 104857600 0 2000000 0 5000 6000\n"
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, batch_chan, 0, late_sample}})
    state_after_late = :sys.get_state(worker_pid)
    c_still_dead = Enum.find(state_after_late.containers, &(&1.id == full_id))
    refute Map.has_key?(c_still_dead, :cpu_text)
    refute Map.has_key?(c_still_dead, :ram_bytes)
    refute Map.has_key?(state_after_late.container_ctm_samples, short_id)

    # Refresh marking a previously running container (worker) as exited must not copy stale stats
    GenServer.cast(worker_pid, :refresh_containers)
    assert_receive {:list_chan, refresh_chan}, 1000

    exited_ps =
      "{\"ID\":\"#{full_id}\",\"Names\":\"api\",\"Image\":\"nginx\",\"Status\":\"Exited (0)\",\"State\":\"exited\"}\n" <>
        "{\"ID\":\"#{full_id2}\",\"Names\":\"worker\",\"Image\":\"alpine\",\"Status\":\"Exited (0)\",\"State\":\"exited\"}\n"

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, refresh_chan, 0, exited_ps}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, refresh_chan}})

    assert_receive {:containers_updated, "batch-lifecycle-server", after_refresh}, 1000
    c_worker_exited = Enum.find(after_refresh, &(&1.id == full_id2))
    assert c_worker_exited.state == "exited"
    refute Map.has_key?(c_worker_exited, :ram_bytes)
    refute Map.has_key?(c_worker_exited, :cpu_text)
    assert :sys.get_state(worker_pid).container_ctm_samples == %{}

    # Populate batch env and verify disconnect resets all batch state
    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, batch_chan, 0, "CTM_HDR: 4194304 2\n"}})
    _ = :sys.get_state(worker_pid)
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_conn}})

    state_after = :sys.get_state(worker_pid)
    assert state_after.container_stats_mode == nil
    assert state_after.container_stats_buffer == ""
    assert state_after.container_ctm_samples == %{}
    assert state_after.container_ctm_env == nil

    stop_supervised(ServerWorker)
  end

  test "exec_container_action executes docker command and returns result" do
    profile =
      Profile.new(%{
        "id" => "action-test-server",
        "host_name" => "10.0.0.99",
        "host_pattern" => "action-test-server",
        "port" => 22,
        "user" => "root"
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.99", 22, _opts -> {:ok, :dummy_conn} end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_list_channel)
      {:ok, :dummy_list_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_list_channel, cmd ->
      assert String.contains?(cmd, "docker ps -a")
      :ok
    end)
    |> expect(:open_channel, fn :dummy_conn ->
      send(test_pid, :opened_action_channel)
      {:ok, :dummy_action_channel}
    end)
    |> expect(:exec, fn :dummy_conn, :dummy_action_channel, cmd ->
      assert String.contains?(cmd, "docker stop")
      :ok
    end)
    |> stub(:open_channel, fn _conn -> {:ok, :dummy_channel} end)
    |> stub(:exec, fn _conn, _chan, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive :opened_list_channel, 1000

    task =
      Task.async(fn ->
        ServerWorker.exec_container_action(worker_pid, :stop, "c1")
      end)

    assert_receive :opened_action_channel, 1000

    send(worker_pid, {:ssh_cm, :dummy_conn, {:data, :dummy_action_channel, 0, "c1\n"}})
    send(worker_pid, {:ssh_cm, :dummy_conn, {:closed, :dummy_action_channel}})

    res = Task.await(task)
    assert res == {:ok, "c1"}

    stop_supervised(ServerWorker)
  end

  test "recovers and reconnects when SSH connect fails with timeout" do
    profile =
      Profile.new(%{
        host_pattern: "conn-fail-server",
        host_name: "10.0.0.89",
        user: "root",
        port: 22
      })

    test_pid = self()

    # First connect fails with :timeout
    Mock
    |> expect(:connect, fn "10.0.0.89", 22, _ ->
      send(test_pid, :first_connect_failed)
      {:error, :timeout}
    end)
    # Second connect succeeds
    |> expect(:connect, fn "10.0.0.89", 22, _ ->
      send(test_pid, :second_connect_succeeded)
      {:ok, :dummy_conn2}
    end)
    |> stub(:open_channel, fn _conn -> {:ok, :dummy_chan} end)
    |> stub(:exec, fn _conn, _chan, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, _worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive :first_connect_failed, 1000
    assert_receive {:status_updated, "conn-fail-server", :connecting}, 1000
    assert_receive :second_connect_succeeded, 2500

    stop_supervised(ServerWorker)
  end

  test "Native SSHClient connects without invalid option errors" do
    # When connecting to a closed port, it should return a connection/network error, NOT {:error, {:options, ...}}
    result =
      Caudata.SSHClient.Native.connect("127.0.0.1", 59999,
        user: "testuser",
        password: "testpassword"
      )

    case result do
      {:error, {:options, _}} ->
        flunk("Native.connect passed invalid options to :ssh.connect: #{inspect(result)}")

      {:error, _network_reason} ->
        :ok

      {:ok, conn} ->
        Caudata.SSHClient.Native.close(conn)
        :ok
    end
  end

  test "recovers immediately when monitored conn_ref process dies" do
    profile =
      Profile.new(%{
        host_pattern: "conn-proc-die-server",
        host_name: "10.0.0.86",
        user: "root",
        port: 22
      })

    test_pid = self()
    # Spawn a fake connection process that we can kill to simulate socket/process death
    fake_conn_pid =
      spawn(fn ->
        receive do
          :die -> :ok
        end
      end)

    Mock
    |> expect(:connect, fn "10.0.0.86", 22, _ ->
      {:ok, fake_conn_pid}
    end)
    |> expect(:open_channel, fn ^fake_conn_pid ->
      send(test_pid, :opened_list_chan)
      {:ok, :dummy_list_chan}
    end)
    |> expect(:exec, fn ^fake_conn_pid, :dummy_list_chan, _cmd ->
      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)
    # Reconnect expectation
    |> expect(:connect, fn "10.0.0.86", 22, _ ->
      send(test_pid, :reconnected_after_proc_death)
      {:ok, :dummy_conn2}
    end)
    |> stub(:open_channel, fn _conn -> {:ok, :dummy_chan2} end)
    |> stub(:exec, fn _conn, _chan, _cmd -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive :opened_list_chan, 1000

    # Close list channel to transition to connected
    send(worker_pid, {:ssh_cm, fake_conn_pid, {:closed, :dummy_list_chan}})
    assert_receive {:status_updated, "conn-proc-die-server", :connected}, 1000

    # Kill the fake connection process (simulates SSH connection crash during sleep/wake)
    send(fake_conn_pid, :die)

    # Worker should detect :DOWN immediately and broadcast :connecting, then reconnect
    assert_receive {:status_updated, "conn-proc-die-server", :connecting}, 1000
    assert_receive :reconnected_after_proc_death, 2500

    stop_supervised(ServerWorker)
  end

  test "recovers when health check detects dead connection or failure" do
    profile =
      Profile.new(%{
        host_pattern: "health-check-fail-server",
        host_name: "10.0.0.85",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.85", 22, _ ->
      {:ok, :dummy_conn1}
    end)
    |> expect(:open_channel, fn :dummy_conn1 ->
      send(test_pid, :opened_list_chan1)
      {:ok, :dummy_list_chan}
    end)
    |> expect(:exec, fn :dummy_conn1, :dummy_list_chan, _cmd ->
      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)
    # Reconnect expectation
    |> expect(:connect, fn "10.0.0.85", 22, _ ->
      send(test_pid, :reconnected_after_health_fail)
      {:ok, :dummy_conn2}
    end)
    |> stub(:open_channel, fn _conn -> {:ok, :dummy_chan2} end)
    |> stub(:exec, fn _conn, _chan, _cmd -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive :opened_list_chan1, 1000

    # Transition to connected
    send(worker_pid, {:ssh_cm, :dummy_conn1, {:closed, :dummy_list_chan}})
    assert_receive {:status_updated, "health-check-fail-server", :connected}, 1000

    # Send health check failure message (e.g. from open_channel exit/timeout)
    send(worker_pid, {:health_check_result, :dummy_conn1, {:error, :closed}})

    assert_receive {:status_updated, "health-check-fail-server", :connecting}, 1000
    assert_receive :reconnected_after_health_fail, 2500

    stop_supervised(ServerWorker)
  end

  test "Native SSHClient open_channel safely catches exits without crashing caller" do
    dead_pid = spawn(fn -> :ok end)
    Process.sleep(20)

    # Calling open_channel on a dead PID should return {:error, ...}, not raise an exit
    result = Caudata.SSHClient.Native.open_channel(dead_pid)
    assert match?({:error, _}, result)
  end

  test "discovery timeout triggers reconnect if container discovery hangs" do
    profile =
      Profile.new(%{
        host_pattern: "discovery-hang-server",
        host_name: "10.0.0.77",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.77", 22, _ ->
      send(test_pid, :first_connected)
      {:ok, :dummy_conn_hang}
    end)
    |> expect(:open_channel, fn :dummy_conn_hang ->
      send(test_pid, :opened_hang_list_chan)
      {:ok, :hang_list_chan}
    end)
    |> expect(:exec, fn :dummy_conn_hang, :hang_list_chan, _cmd ->
      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)
    # Reconnect expectation after discovery timeout
    |> expect(:connect, fn "10.0.0.77", 22, _ ->
      send(test_pid, :reconnected_after_discovery_timeout)
      {:ok, :dummy_conn_ok}
    end)
    |> stub(:open_channel, fn _conn -> {:ok, :chan_ok} end)
    |> stub(:exec, fn _conn, _chan, _cmd -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive :first_connected, 1000
    assert_receive :opened_hang_list_chan, 1000

    # Simulate discovery timeout message firing
    send(worker_pid, :discovery_timeout)

    assert_receive {:status_updated, "discovery-hang-server", :connecting}, 1000
    assert_receive :reconnected_after_discovery_timeout, 2500

    stop_supervised(ServerWorker)
  end

  test "refresh_containers triggers reconnect when open_channel fails on broken connection" do
    profile =
      Profile.new(%{
        host_pattern: "refresh-fail-server",
        host_name: "10.0.0.78",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.78", 22, _ ->
      {:ok, :dummy_conn1}
    end)
    |> expect(:open_channel, fn :dummy_conn1 ->
      send(test_pid, :opened_list_chan1)
      {:ok, :list_chan1}
    end)
    |> expect(:exec, fn :dummy_conn1, :list_chan1, _cmd ->
      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)
    # On refresh, open_channel fails with {:error, :closed}
    |> expect(:open_channel, fn :dummy_conn1 ->
      {:error, :closed}
    end)
    # Reconnect expectation
    |> expect(:connect, fn "10.0.0.78", 22, _ ->
      send(test_pid, :reconnected_after_refresh_fail)
      {:ok, :dummy_conn2}
    end)
    |> stub(:open_channel, fn _conn -> {:ok, :chan2} end)
    |> stub(:exec, fn _conn, _chan, _cmd -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive :opened_list_chan1, 1000

    # Finish initial discovery to transition to :connected
    send(worker_pid, {:ssh_cm, :dummy_conn1, {:closed, :list_chan1}})
    assert_receive {:status_updated, "refresh-fail-server", :connected}, 1000

    # User or UI triggers refresh_containers
    GenServer.cast(worker_pid, :refresh_containers)

    assert_receive {:status_updated, "refresh-fail-server", :connecting}, 1000
    assert_receive :reconnected_after_refresh_fail, 2500

    stop_supervised(ServerWorker)
  end

  test "reconnection resumes streaming when container was rebuilt with new ID during disconnect" do
    profile =
      Profile.new(%{
        host_pattern: "rebuild-reconnect-server",
        host_name: "10.0.0.79",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.79", 22, _ ->
      {:ok, :dummy_conn1}
    end)
    |> expect(:open_channel, fn :dummy_conn1 ->
      send(test_pid, :opened_list_chan1)
      {:ok, :list_chan1}
    end)
    |> expect(:exec, fn :dummy_conn1, :list_chan1, _cmd ->
      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)
    # Streaming channel for old container
    |> expect(:open_channel, fn :dummy_conn1 ->
      {:ok, :log_chan1}
    end)
    |> expect(:exec, fn :dummy_conn1, :log_chan1, _cmd ->
      :ok
    end)
    # Reconnect connection
    |> expect(:connect, fn "10.0.0.79", 22, _ ->
      {:ok, :dummy_conn2}
    end)
    |> expect(:open_channel, fn :dummy_conn2 ->
      send(test_pid, :opened_list_chan2)
      {:ok, :list_chan2}
    end)
    |> expect(:exec, fn :dummy_conn2, :list_chan2, _cmd ->
      :ok
    end)
    # Streaming channel for new container ID!
    |> expect(:open_channel, fn :dummy_conn2 ->
      send(test_pid, :stream_started_for_rebuilt_container)
      {:ok, :log_chan2}
    end)
    |> expect(:exec, fn :dummy_conn2, :log_chan2, _cmd ->
      :ok
    end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker, {profile, ssh_client: Mock, enable_events: false, log_debounce_delay: 0}}
      )

    assert_receive :opened_list_chan1, 1000

    # Initial discovery with old container ID: "c_old_111", name: "my-app"
    docker_output_1 =
      "===DOCKER===\n{\"ID\":\"c_old_111\",\"Names\":\"my-app\",\"Image\":\"app:v1\",\"Status\":\"Up 2 hours\",\"State\":\"running\"}\n===OS===\nLinux\n"

    send(worker_pid, {:ssh_cm, :dummy_conn1, {:data, :list_chan1, 0, docker_output_1}})
    send(worker_pid, {:ssh_cm, :dummy_conn1, {:closed, :list_chan1}})

    assert_receive {:status_updated, "rebuild-reconnect-server", :connected}, 1000

    # Start streaming logs for "c_old_111"
    :ok = GenServer.call(worker_pid, {:stream_container_logs, "c_old_111"})

    # Disconnect SSH connection
    send(worker_pid, {:ssh_cm, :dummy_conn1, {:closed, :dummy_conn1}})
    assert_receive {:status_updated, "rebuild-reconnect-server", :connecting}, 1000

    assert_receive :opened_list_chan2, 1500

    # Reconnect occurs with new container ID: "c_new_222", but same name: "my-app"
    docker_output_2 =
      "===DOCKER===\n{\"ID\":\"c_new_222\",\"Names\":\"my-app\",\"Image\":\"app:v2\",\"Status\":\"Up 5 seconds\",\"State\":\"running\"}\n===OS===\nLinux\n"

    send(worker_pid, {:ssh_cm, :dummy_conn2, {:data, :list_chan2, 0, docker_output_2}})
    send(worker_pid, {:ssh_cm, :dummy_conn2, {:closed, :list_chan2}})

    # Should broadcast container_rebuilt to PubSub
    assert_receive {:container_rebuilt, "rebuild-reconnect-server", "my-app", "c_old_111",
                    "c_new_222"},
                   1000

    # And should start streaming on the new container
    assert_receive :stream_started_for_rebuilt_container, 1000

    stop_supervised(ServerWorker)
  end

  test "stale ssh_connect_failed does not disconnect current connection" do
    profile =
      Profile.new(%{
        host_pattern: "stale-connect-server",
        host_name: "10.0.0.80",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.80", 22, _ ->
      {:ok, :dummy_conn1}
    end)
    |> expect(:open_channel, fn :dummy_conn1 ->
      send(test_pid, :opened_list_chan1)
      {:ok, :list_chan1}
    end)
    |> expect(:exec, fn :dummy_conn1, :list_chan1, _cmd ->
      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive {:status_updated, "stale-connect-server", :connecting}, 1000
    assert_receive :opened_list_chan1, 1000

    send(worker_pid, {:ssh_cm, :dummy_conn1, {:closed, :list_chan1}})
    assert_receive {:status_updated, "stale-connect-server", :connected}, 1000

    # A stale connect failed message from a previous attempt arrives with an old task ref
    old_task_ref = make_ref()
    send(worker_pid, {:ssh_connect_failed, old_task_ref, :timeout})

    # Ensure worker did NOT disconnect
    refute_receive {:status_updated, "stale-connect-server", :connecting}, 200
    assert ServerWorker.get_status(worker_pid) == :connected

    stop_supervised(ServerWorker)
  end

  test "update_profile reconnects immediately when credentials change" do
    profile =
      Profile.new(%{
        host_pattern: "update-profile-server",
        host_name: "10.0.0.81",
        user: "root",
        port: 22
      })

    test_pid = self()

    # Initial connect fails
    Mock
    |> expect(:connect, fn "10.0.0.81", 22, _ ->
      send(test_pid, :first_connect_attempt)
      {:error, :econnrefused}
    end)
    # After profile update with corrected host, it connects immediately to new host
    |> expect(:connect, fn "10.0.0.82", 22, _ ->
      send(test_pid, :connected_to_updated_host)
      {:ok, :dummy_conn_updated}
    end)
    |> stub(:open_channel, fn _conn -> {:ok, :dummy_chan} end)
    |> stub(:exec, fn _conn, _chan, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive :first_connect_attempt, 1000

    # Update profile with corrected host
    updated_profile = %{profile | host_name: "10.0.0.82"}
    GenServer.cast(worker_pid, {:update_profile, updated_profile})

    # Should immediately attempt connection to new host without waiting for backoff
    assert_receive :connected_to_updated_host, 1000

    stop_supervised(ServerWorker)
  end

  test "restarts batch stats channel when enabled_services changes and applies service CTM RAM" do
    profile =
      Profile.new(%{
        host_pattern: "svc-ram-server",
        host_name: "10.0.0.85",
        user: "root",
        port: 22,
        enabled_services: ["systemd:nginx.service"]
      })

    test_pid = self()
    chan_counter = :atomics.new(1, [])

    Mock
    |> stub(:connect, fn "10.0.0.85", 22, _ -> {:ok, :svc_conn} end)
    |> stub(:open_channel, fn :svc_conn ->
      idx = :atomics.add_get(chan_counter, 1, 1)
      {:ok, {:chan, idx}}
    end)
    |> stub(:exec, fn :svc_conn, chan, cmd ->
      cond do
        String.contains?(cmd, "===DOCKER===") ->
          send(test_pid, {:discovery_chan, chan})

        String.contains?(cmd, "caudata-batch-stats") ->
          send(test_pid, {:stats_exec, chan, cmd})

        true ->
          :ok
      end

      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock, enable_events: false, enable_metrics: true, stats_debounce_delay: 10}}
      )

    assert_receive {:discovery_chan, list_chan}, 1000

    discovery_out =
      "===DOCKER===\n===OS===\nLinux\n===SYSTEMD===\nnginx.service loaded active running nginx\n===LAUNCHD===\n"

    send(worker_pid, {:ssh_cm, :svc_conn, {:data, list_chan, 0, discovery_out}})
    send(worker_pid, {:ssh_cm, :svc_conn, {:eof, list_chan}})
    send(worker_pid, {:ssh_cm, :svc_conn, {:closed, list_chan}})

    assert_receive {:stats_exec, stats_chan, cmd1}, 1000
    assert cmd1 =~ "nginx.service"
    # Consume initial discovery broadcast before sending CTM sample
    assert_receive {:containers_updated, "svc-ram-server", _initial_containers}, 1000

    ctm_chunk =
      "CTM_HDR: 8388608 4\nCTM: systemd:nginx.service 0 1000 52428800 1048576 250000 0 0 0\n"

    send(worker_pid, {:ssh_cm, :svc_conn, {:data, stats_chan, 0, ctm_chunk}})

    assert_receive {:containers_updated, "svc-ram-server", containers}, 1000
    nginx = Enum.find(containers, &(&1.id == "systemd:nginx.service"))
    assert nginx.ram_bytes == 51_380_224
    assert nginx.ram_text == "49MiB / 8GiB"

    # Adding a launchd service restarts batch stats channel with the new label
    updated = %{
      profile
      | enabled_services: ["systemd:nginx.service", "launchd:com.example.worker"]
    }

    GenServer.cast(worker_pid, {:update_profile, updated})

    assert_receive {:stats_exec, _stats_chan2, cmd2}, 1000
    assert cmd2 =~ "com.example.worker"

    stop_supervised(ServerWorker)
  end

  test "refresh does not spawn duplicate connect tasks while connect is in flight" do
    profile =
      Profile.new(%{
        host_pattern: "dedup-connect-server",
        host_name: "10.0.0.83",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, 1, fn "10.0.0.83", 22, _ ->
      send(test_pid, :connect_started)
      Process.sleep(100)
      {:ok, :dedup_conn}
    end)
    |> stub(:open_channel, fn _conn -> {:ok, :dummy_chan} end)
    |> stub(:exec, fn _conn, _chan, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive :connect_started, 1000
    # Refresh while conn_task_ref is still in flight should be ignored
    send(worker_pid, :refresh)
    Process.sleep(150)

    stop_supervised(ServerWorker)
  end

  test "stops auto-reconnect immediately on permanent config error and resumes after update_profile" do
    profile =
      Profile.new(%{
        host_pattern: "perm-error-server",
        host_name: "10.0.0.84",
        user: nil,
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, 1, fn "10.0.0.84", 22, _ ->
      send(test_pid, :missing_user_failed)
      {:error, :missing_user}
    end)
    |> expect(:connect, 1, fn "10.0.0.84", 22, _ ->
      send(test_pid, :reconnected_after_fix)
      {:ok, :fixed_conn}
    end)
    |> stub(:open_channel, fn _conn -> {:ok, :dummy_chan} end)
    |> stub(:exec, fn _conn, _chan, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive :missing_user_failed, 1000
    assert_receive {:status_updated, "perm-error-server", :disconnected}, 1000
    assert ServerWorker.get_status(worker_pid) == :disconnected

    # Fixing user via update_profile transitions back to connecting and succeeds
    GenServer.cast(worker_pid, {:update_profile, %{profile | user: "root"}})
    assert_receive :reconnected_after_fix, 1000

    stop_supervised(ServerWorker)
  end

  test "pauses auto-reconnect after consecutive authentication failures with gentler backoff" do
    profile =
      Profile.new(%{
        host_pattern: "auth-fail-server",
        host_name: "10.0.0.87",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, 1, fn "10.0.0.87", 22, _ ->
      send(test_pid, :auth_attempt)
      {:error, ~c"Unable to connect using the available authentication methods"}
    end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive :auth_attempt, 1000
    assert_receive {:status_updated, "auth-fail-server", :connecting}, 1000

    # First auth failure must keep retrying with at least 2s backoff (no premature pause).
    assert ServerWorker.get_status(worker_pid) == :connecting
    state = :sys.get_state(worker_pid)
    assert state.auth_failures == 1
    assert state.reconnect_delay >= 4_000

    # Failures 2..4 keep the worker in :connecting so slow SSH agent wakeups can recover.
    for expected_failures <- 2..4 do
      task_ref = make_ref()
      :sys.replace_state(worker_pid, &%{&1 | conn_task_ref: task_ref})

      send(
        worker_pid,
        {:ssh_connect_failed, task_ref,
         ~c"Unable to connect using the available authentication methods"}
      )

      next_state = :sys.get_state(worker_pid)
      assert next_state.status == :connecting
      assert next_state.auth_failures == expected_failures
      assert next_state.reconnect_timer != nil
    end

    # 5th consecutive auth failure pauses auto-reconnect to avoid lockout.
    task_ref = make_ref()
    :sys.replace_state(worker_pid, &%{&1 | conn_task_ref: task_ref})

    send(
      worker_pid,
      {:ssh_connect_failed, task_ref,
       ~c"Unable to connect using the available authentication methods"}
    )

    assert_receive {:status_updated, "auth-fail-server", :disconnected}, 1000
    assert ServerWorker.get_status(worker_pid) == :disconnected
    assert :sys.get_state(worker_pid).reconnect_timer == nil

    stop_supervised(ServerWorker)
  end

  test "discovery reconnect stays connected even when active container stream open is slow" do
    profile =
      Profile.new(%{
        host_pattern: "slow-stream-reconnect-server",
        host_name: "10.0.0.90",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.90", 22, _ -> {:ok, :conn1} end)
    |> expect(:open_channel, fn :conn1 ->
      send(test_pid, :opened_list_chan1)
      {:ok, :list_chan1}
    end)
    |> expect(:exec, fn :conn1, :list_chan1, _cmd -> :ok end)
    |> expect(:open_channel, fn :conn1 -> {:ok, :log_chan1} end)
    |> expect(:exec, fn :conn1, :log_chan1, _cmd -> :ok end)
    |> expect(:connect, fn "10.0.0.90", 22, _ -> {:ok, :conn2} end)
    |> expect(:open_channel, fn :conn2 ->
      send(test_pid, :opened_list_chan2)
      {:ok, :list_chan2}
    end)
    |> expect(:exec, fn :conn2, :list_chan2, _cmd -> :ok end)
    |> expect(:open_channel, fn :conn2 ->
      # Exceeds default 5s GenServer.call timeout to prove ServerWorker does not block or crash.
      send(test_pid, :slow_log_open_started)
      Process.sleep(5_200)
      send(test_pid, :slow_log_open_finished)
      {:ok, :log_chan2}
    end)
    |> expect(:exec, fn :conn2, :log_chan2, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker, {profile, ssh_client: Mock, enable_events: false, log_debounce_delay: 0}}
      )

    assert_receive :opened_list_chan1, 1000

    docker_output =
      "===DOCKER===\n{\"ID\":\"active_c1\",\"Names\":\"app\",\"Image\":\"app:v1\",\"Status\":\"Up 1m\",\"State\":\"running\"}\n===OS===\nLinux\n"

    send(worker_pid, {:ssh_cm, :conn1, {:data, :list_chan1, 0, docker_output}})
    send(worker_pid, {:ssh_cm, :conn1, {:closed, :list_chan1}})
    assert_receive {:status_updated, "slow-stream-reconnect-server", :connected}, 1000

    :ok = GenServer.call(worker_pid, {:stream_container_logs, "active_c1"})

    # Trigger reconnect
    send(worker_pid, {:ssh_cm, :conn1, {:closed, :conn1}})
    assert_receive {:status_updated, "slow-stream-reconnect-server", :connecting}, 1000
    assert_receive :opened_list_chan2, 2000

    send(worker_pid, {:ssh_cm, :conn2, {:data, :list_chan2, 0, docker_output}})
    send(worker_pid, {:ssh_cm, :conn2, {:closed, :list_chan2}})

    assert_receive {:status_updated, "slow-stream-reconnect-server", :connected}, 1000
    assert_receive :slow_log_open_started, 1000

    # ServerWorker stays responsive and connected while ContainerWorker is blocked opening log stream.
    assert ServerWorker.get_status(worker_pid) == :connected
    assert_receive :slow_log_open_finished, 6_000
    assert Process.alive?(worker_pid)
    assert ServerWorker.get_status(worker_pid) == :connected

    stop_supervised(ServerWorker)
  end

  test "reconnects immediately when monitoring channel open fails with :closed after discovery" do
    profile =
      Profile.new(%{
        host_pattern: "monitoring-closed-server",
        host_name: "10.0.0.91",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.91", 22, _ -> {:ok, :conn1} end)
    |> expect(:open_channel, fn :conn1 ->
      send(test_pid, :opened_list_chan1)
      {:ok, :list_chan1}
    end)
    |> expect(:exec, fn :conn1, :list_chan1, _cmd -> :ok end)
    |> expect(:open_channel, fn :conn1 -> {:error, :closed} end)
    |> expect(:connect, fn "10.0.0.91", 22, _ ->
      send(test_pid, :reconnected_after_closed_events)
      {:ok, :conn2}
    end)
    |> stub(:open_channel, fn :conn2 -> {:ok, :chan2} end)
    |> stub(:exec, fn :conn2, _chan, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker, {profile, ssh_client: Mock, enable_events: true, enable_metrics: false}}
      )

    assert_receive :opened_list_chan1, 1000
    send(worker_pid, {:ssh_cm, :conn1, {:closed, :list_chan1}})

    # Must not falsely broadcast :connected when events channel fails with :closed.
    refute_receive {:status_updated, "monitoring-closed-server", :connected}, 200
    assert_receive :reconnected_after_closed_events, 2000

    stop_supervised(ServerWorker)
  end

  test "clears conn_task_ref and reconnects when connect task is killed abnormally" do
    profile =
      Profile.new(%{
        host_pattern: "task-kill-server",
        host_name: "10.0.0.92",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.92", 22, _ ->
      send(test_pid, {:connect_task_pid, self()})
      Process.sleep(5_000)
      {:ok, :never_used}
    end)
    |> expect(:connect, fn "10.0.0.92", 22, _ ->
      send(test_pid, :reconnected_after_task_kill)
      {:ok, :conn2}
    end)
    |> stub(:open_channel, fn _conn -> {:ok, :chan2} end)
    |> stub(:exec, fn _conn, _chan, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, _worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive {:connect_task_pid, task_pid}, 1000
    Process.exit(task_pid, :kill)

    assert_receive :reconnected_after_task_kill, 2000
    stop_supervised(ServerWorker)
  end

  test "restarts owned ConnectionPool and updates workers when pool exits abnormally" do
    profile =
      Profile.new(%{
        host_pattern: "pool-restart-server",
        host_name: "10.0.0.93",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.93", 22, _ -> {:ok, :conn1} end)
    |> expect(:open_channel, fn :conn1 ->
      send(test_pid, :opened_list_chan)
      {:ok, :list_chan}
    end)
    |> expect(:exec, fn :conn1, :list_chan, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker, {profile, ssh_client: Mock, use_pool: true, enable_events: false}}
      )

    assert_receive :opened_list_chan, 1000

    docker_output =
      "===DOCKER===\n{\"ID\":\"c1\",\"Names\":\"app\",\"Image\":\"app:v1\",\"Status\":\"Up 1m\",\"State\":\"running\"}\n===OS===\nLinux\n"

    send(worker_pid, {:ssh_cm, :conn1, {:data, :list_chan, 0, docker_output}})
    send(worker_pid, {:ssh_cm, :conn1, {:closed, :list_chan}})
    Process.sleep(50)

    old_pool = :sys.get_state(worker_pid).pool
    assert is_pid(old_pool)
    assert Process.alive?(old_pool)

    Process.exit(old_pool, :kill)
    Process.sleep(100)

    new_pool = :sys.get_state(worker_pid).pool
    assert is_pid(new_pool)
    assert new_pool != old_pool
    assert Process.alive?(new_pool)

    assert [%{conn_ref: :conn1, is_primary: true}] =
             Caudata.SSH.ConnectionPool.get_status(new_pool).connections

    {:ok, c_pid} = Caudata.ServerSupervisor.lookup_container_worker("pool-restart-server", "c1")
    assert :sys.get_state(c_pid).pool == new_pool

    stop_supervised(ServerWorker)
  end

  test "suspends restarted owned ConnectionPool when conn_ref is nil while connecting" do
    profile =
      Profile.new(%{
        host_pattern: "pool-restart-connecting-server",
        host_name: "10.0.0.94",
        user: "root",
        port: 22
      })

    Mock
    |> expect(:connect, fn "10.0.0.94", 22, _ ->
      Process.sleep(5_000)
      {:ok, :never_used}
    end)

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker, {profile, ssh_client: Mock, use_pool: true, enable_events: false}}
      )

    state = :sys.get_state(worker_pid)
    assert state.status == :connecting
    assert is_nil(state.conn_ref)
    old_pool = state.pool

    Process.exit(old_pool, :kill)
    Process.sleep(100)

    new_pool = :sys.get_state(worker_pid).pool
    assert is_pid(new_pool)
    assert new_pool != old_pool
    assert :sys.get_state(new_pool).suspended == true

    stop_supervised(ServerWorker)
  end

  test "registers primary_conn on restarted owned ConnectionPool during discovery" do
    profile =
      Profile.new(%{
        host_pattern: "pool-restart-discovery-server",
        host_name: "10.0.0.95",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.95", 22, _ -> {:ok, :conn1} end)
    |> expect(:open_channel, fn :conn1 ->
      send(test_pid, :discovery_opened)
      {:ok, :list_chan}
    end)
    |> expect(:exec, fn :conn1, :list_chan, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker, {profile, ssh_client: Mock, use_pool: true, enable_events: false}}
      )

    assert_receive :discovery_opened, 1000

    state = :sys.get_state(worker_pid)
    assert state.status == :connecting
    assert state.conn_ref == :conn1
    old_pool = state.pool

    Process.exit(old_pool, :kill)
    Process.sleep(100)

    new_pool = :sys.get_state(worker_pid).pool
    assert is_pid(new_pool)
    assert new_pool != old_pool
    refute :sys.get_state(new_pool).suspended

    assert [%{conn_ref: :conn1, is_primary: true}] =
             Caudata.SSH.ConnectionPool.get_status(new_pool).connections

    stop_supervised(ServerWorker)
  end

  test "pauses metrics, batch stats, and streams when idle while keeping events and metrics intact, then resumes on set_active(true)" do
    profile =
      Profile.new(%{
        host_pattern: "idle-pause-server",
        host_name: "10.0.0.96",
        user: "root",
        port: 22
      })

    test_pid = self()
    chan_counter = :counters.new(1, [])

    Mock
    |> expect(:connect, fn "10.0.0.96", 22, _ -> {:ok, :conn_idle} end)
    |> stub(:open_channel, fn :conn_idle ->
      :counters.add(chan_counter, 1, 1)
      n = :counters.get(chan_counter, 1)
      {:ok, :"idle_ch_#{n}"}
    end)
    |> stub(:exec, fn :conn_idle, chan, cmd ->
      cond do
        String.contains?(cmd, "===DOCKER===") ->
          send(test_pid, {:opened_list, chan})

        String.contains?(cmd, "docker events") ->
          send(test_pid, {:opened_events, chan})

        String.contains?(cmd, "METRICS:") ->
          send(test_pid, {:opened_metrics, chan})

        String.contains?(cmd, "caudata-batch-stats") ->
          send(test_pid, {:opened_stats, chan, cmd})

        String.contains?(cmd, "docker logs") ->
          send(test_pid, {:opened_logs, chan})

        true ->
          :ok
      end

      :ok
    end)
    |> stub(:close_channel, fn :conn_idle, chan ->
      send(test_pid, {:closed_chan, chan})
      :ok
    end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock,
          enable_events: true,
          enable_metrics: true,
          log_debounce_delay: 0,
          stats_debounce_delay: 0}}
      )

    assert_receive {:opened_list, list_ch}, 1000

    docker_output =
      "===DOCKER===\n{\"ID\":\"c_idle_1\",\"Names\":\"app\",\"Image\":\"app:v1\",\"Status\":\"Up 1m\",\"State\":\"running\"}\n===OS===\nLinux\n"

    send(worker_pid, {:ssh_cm, :conn_idle, {:data, list_ch, 0, docker_output}})
    send(worker_pid, {:ssh_cm, :conn_idle, {:closed, list_ch}})

    assert_receive {:opened_events, events_ch}, 1000
    assert_receive {:opened_metrics, metrics_ch}, 1000
    assert_receive {:opened_stats, stats_ch, stats_cmd}, 1000
    assert stats_cmd =~ "while IFS= read -r _cl; do :; done"
    assert stats_cmd =~ "_kc TERM"
    assert_receive {:status_updated, "idle-pause-server", :connected}, 1000

    # Feed metrics sample and start streaming active container
    send(
      worker_pid,
      {:ssh_cm, :conn_idle,
       {:data, metrics_ch, 0, "METRICS: 20 50 8388608 4194304 104857600 20971520 20 100 50\n"}}
    )

    :ok = GenServer.call(worker_pid, {:stream_container_logs, "c_idle_1"})
    assert_receive {:opened_logs, logs_ch}, 1000
    assert ServerWorker.get_metrics(worker_pid) != nil

    # Mark inactive and trigger idle timeout
    ServerWorker.set_active(worker_pid, false)
    Process.sleep(20)
    assert :sys.get_state(worker_pid).idle_timer != nil

    send(worker_pid, :enter_idle)

    assert_receive {:closed_chan, ^metrics_ch}, 1000
    assert_receive {:closed_chan, ^stats_ch}, 1000
    assert_receive {:closed_chan, ^logs_ch}, 1000
    refute_receive {:closed_chan, ^events_ch}, 100

    paused_state = :sys.get_state(worker_pid)
    assert paused_state.status == :connected
    assert paused_state.telemetry_paused == true
    assert paused_state.events_channel_id == events_ch
    assert paused_state.metrics_channel_id == nil
    assert paused_state.container_stats_channel_id == nil
    # Cached metrics preserved so UI doesn't flash "Connecting...", while delta samples reset
    assert paused_state.metrics != nil
    assert paused_state.container_ctm_samples == %{}
    assert paused_state.container_net_samples == %{}

    # Refresh triggered while paused keeps telemetry paused (no metrics/stats/logs reopened)
    GenServer.cast(worker_pid, :refresh_containers)
    assert_receive {:opened_list, list_ch2}, 1000
    send(worker_pid, {:ssh_cm, :conn_idle, {:data, list_ch2, 0, docker_output}})
    send(worker_pid, {:ssh_cm, :conn_idle, {:closed, list_ch2}})
    refute_receive {:opened_metrics, _}, 150
    refute_receive {:opened_stats, _}, 50
    refute_receive {:opened_logs, _}, 50

    # Focusing again resumes metrics, stats, and active container log stream
    ServerWorker.set_active(worker_pid, true)
    assert_receive {:opened_metrics, _metrics_ch2}, 1000
    assert_receive {:opened_stats, _stats_ch2, _cmd2}, 1000
    assert_receive {:opened_logs, _logs_ch2}, 1000
    refute :sys.get_state(worker_pid).telemetry_paused

    stop_supervised(ServerWorker)
  end

  test "auto-restarts docker events channel on unexpected close and refreshes containers, but stops on exit status 127" do
    profile =
      Profile.new(%{
        host_pattern: "events-restart-server",
        host_name: "10.0.0.97",
        user: "root",
        port: 22
      })

    test_pid = self()
    chan_counter = :counters.new(1, [])

    Mock
    |> expect(:connect, fn "10.0.0.97", 22, _ -> {:ok, :conn_ev} end)
    |> stub(:open_channel, fn :conn_ev ->
      :counters.add(chan_counter, 1, 1)
      {:ok, :"ev_ch_#{:counters.get(chan_counter, 1)}"}
    end)
    |> stub(:exec, fn :conn_ev, chan, cmd ->
      cond do
        String.contains?(cmd, "===DOCKER===") ->
          send(test_pid, {:list_opened, chan})

        String.contains?(cmd, "docker events") ->
          send(test_pid, {:events_opened, chan})

        true ->
          :ok
      end

      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock, enable_events: true, enable_metrics: false, events_reconnect_delay: 40}}
      )

    assert_receive {:list_opened, list_ch1}, 1000
    send(worker_pid, {:ssh_cm, :conn_ev, {:closed, list_ch1}})
    assert_receive {:events_opened, ev_ch1}, 1000
    assert_receive {:status_updated, "events-restart-server", :connected}, 1000

    # Simulate unexpected close (e.g. Docker daemon restart with exit status 1)
    send(worker_pid, {:ssh_cm, :conn_ev, {:exit_status, ev_ch1, 1}})
    send(worker_pid, {:ssh_cm, :conn_ev, {:closed, ev_ch1}})

    # Events listener should reopen automatically AND trigger a container list refresh
    assert_receive {:events_opened, ev_ch2}, 1000
    assert ev_ch2 != ev_ch1
    assert_receive {:list_opened, list_ch2}, 1000
    send(worker_pid, {:ssh_cm, :conn_ev, {:closed, list_ch2}})

    # Simulate exit status 127 (docker binary not installed): must NOT auto-restart
    send(worker_pid, {:ssh_cm, :conn_ev, {:exit_status, ev_ch2, 127}})
    send(worker_pid, {:ssh_cm, :conn_ev, {:closed, ev_ch2}})

    refute_receive {:events_opened, _}, 250
    assert :sys.get_state(worker_pid).events_channel_id == nil
    assert :sys.get_state(worker_pid).events_reconnect_timer == nil

    stop_supervised(ServerWorker)
  end

  test "fetches crash logs when newly rebuilt container exits before refresh completes" do
    profile =
      Profile.new(%{
        host_pattern: "crash-rebuild-server",
        host_name: "10.0.0.98",
        user: "root",
        port: 22
      })

    test_pid = self()
    chan_counter = :counters.new(1, [])

    Mock
    |> expect(:connect, fn "10.0.0.98", 22, _ -> {:ok, :conn_crash} end)
    |> stub(:open_channel, fn :conn_crash ->
      :counters.add(chan_counter, 1, 1)
      {:ok, :"crash_ch_#{:counters.get(chan_counter, 1)}"}
    end)
    |> stub(:exec, fn :conn_crash, chan, cmd ->
      cond do
        String.contains?(cmd, "===DOCKER===") ->
          send(test_pid, {:list_opened, chan})

        String.contains?(cmd, "docker events") ->
          send(test_pid, {:events_opened, chan})

        String.contains?(cmd, "docker logs") ->
          send(test_pid, {:logs_opened, chan, cmd, self()})

        true ->
          :ok
      end

      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock, enable_events: true, enable_metrics: false, log_debounce_delay: 0}}
      )

    assert_receive {:list_opened, list_ch1}, 1000

    initial_ps =
      "{\"ID\":\"c_old\",\"Names\":\"api\",\"Image\":\"app:v1\",\"Status\":\"Up 10m\",\"State\":\"running\"}\n"

    send(worker_pid, {:ssh_cm, :conn_crash, {:data, list_ch1, 0, initial_ps}})
    send(worker_pid, {:ssh_cm, :conn_crash, {:closed, list_ch1}})
    assert_receive {:events_opened, ev_ch}, 1000

    :ok = GenServer.call(worker_pid, {:stream_container_logs, "c_old"})
    assert_receive {:logs_opened, _old_log_ch, old_cmd, _}, 1000
    assert old_cmd =~ "c_old"

    # Rebuild: old destroyed, new starts and immediately crashes before docker ps finishes
    send(
      worker_pid,
      {:ssh_cm, :conn_crash,
       {:data, ev_ch, 0,
        "{\"status\":\"destroy\",\"id\":\"c_old\",\"Actor\":{\"Attributes\":{\"name\":\"api\"}}}\n"}}
    )

    send(
      worker_pid,
      {:ssh_cm, :conn_crash,
       {:data, ev_ch, 0,
        "{\"status\":\"start\",\"id\":\"c_crashed\",\"Actor\":{\"Attributes\":{\"name\":\"api\"}}}\n"}}
    )

    assert_receive {:container_rebuilt, "crash-rebuild-server", "api", "c_old", "c_crashed"}, 1000
    assert_receive {:list_opened, list_ch2}, 1000

    crashed_ps =
      "{\"ID\":\"c_crashed\",\"Names\":\"api\",\"Image\":\"app:v2\",\"Status\":\"Exited (1) 1 second ago\",\"State\":\"exited\"}\n"

    send(worker_pid, {:ssh_cm, :conn_crash, {:data, list_ch2, 0, crashed_ps}})
    send(worker_pid, {:ssh_cm, :conn_crash, {:closed, list_ch2}})

    # Even though c_crashed is already exited, ServerWorker must still fetch its crash logs once
    assert_receive {:logs_opened, crash_log_ch, crash_cmd, _exec_pid}, 1000
    assert crash_cmd =~ "c_crashed"

    {:ok, cw_pid} =
      Caudata.ServerSupervisor.lookup_container_worker("crash-rebuild-server", "c_crashed")

    stream_pid = Caudata.ContainerWorker.get_stream_channel(cw_pid)
    assert is_pid(stream_pid)

    send(
      stream_pid,
      {:ssh_cm, :conn_crash,
       {:data, crash_log_ch, 1, "2026-12-31T03:00:00.000000000Z FATAL: missing DB_URL\n"}}
    )

    send(stream_pid, {:ssh_cm, :conn_crash, {:eof, crash_log_ch}})
    send(stream_pid, {:ssh_cm, :conn_crash, {:closed, crash_log_ch}})

    Process.sleep(150)

    snapshot = Caudata.LogStore.get_snapshot("crash-rebuild-server/c_crashed")
    assert Enum.any?(snapshot, &(&1.message =~ "FATAL: missing DB_URL"))

    # Stopped container must NOT schedule a reconnect after EOF
    assert :sys.get_state(cw_pid).reconnect_timer == nil

    stop_supervised(ServerWorker)
  end

  test "coalesces burst docker start/restart events into a single refresh and retries non-fatal open_error without disconnecting" do
    profile =
      Profile.new(%{
        host_pattern: "burst-refresh-server",
        host_name: "10.0.0.99",
        user: "root",
        port: 22
      })

    test_pid = self()
    open_attempts = :counters.new(1, [])

    Mock
    |> expect(:connect, 1, fn "10.0.0.99", 22, _ -> {:ok, :conn_burst} end)
    |> stub(:open_channel, fn :conn_burst ->
      :counters.add(open_attempts, 1, 1)
      n = :counters.get(open_attempts, 1)

      case n do
        1 ->
          {:ok, :list_init}

        2 ->
          {:ok, :events_ch}

        3 ->
          send(test_pid, :refresh_open_refused)
          {:error, {:open_error, 2, ~c"no more sessions", ~c""}}

        _ ->
          send(test_pid, {:refresh_opened, :"list_#{n}"})
          {:ok, :"list_#{n}"}
      end
    end)
    |> stub(:exec, fn :conn_burst, chan, cmd ->
      cond do
        chan == :list_init -> send(test_pid, :init_list_exec)
        chan == :events_ch -> send(test_pid, :events_exec)
        String.contains?(cmd, "===DOCKER===") -> send(test_pid, {:refresh_exec, chan})
        true -> :ok
      end

      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock,
          enable_events: true,
          enable_metrics: false,
          event_refresh_debounce_delay: 50,
          refresh_retry_delay: 40}}
      )

    assert_receive {:status_updated, "burst-refresh-server", :connecting}, 1000
    assert_receive :init_list_exec, 1000
    send(worker_pid, {:ssh_cm, :conn_burst, {:closed, :list_init}})
    assert_receive :events_exec, 1000
    assert_receive {:status_updated, "burst-refresh-server", :connected}, 1000

    # Fire a burst of 4 start/restart events within the debounce window
    burst =
      Enum.map_join(1..3, "", fn i ->
        "{\"status\":\"start\",\"id\":\"c#{i}\",\"Actor\":{\"Attributes\":{\"name\":\"svc-#{i}\"}}}\n"
      end) <>
        "{\"status\":\"restart\",\"id\":\"c1\",\"Actor\":{\"Attributes\":{\"name\":\"svc-1\"}}}\n"

    send(worker_pid, {:ssh_cm, :conn_burst, {:data, :events_ch, 0, burst}})

    # First coalesced refresh hits non-fatal :open_error -> must NOT disconnect SSH
    assert_receive :refresh_open_refused, 1000
    refute_receive {:status_updated, "burst-refresh-server", :connecting}, 30
    assert ServerWorker.get_status(worker_pid) == :connected

    # Retry succeeds and runs a single coalesced refresh
    assert_receive {:refresh_exec, retry_chan}, 1000
    send(worker_pid, {:ssh_cm, :conn_burst, {:closed, retry_chan}})
    refute_receive {:refresh_exec, _}, 150

    assert ServerWorker.get_status(worker_pid) == :connected
    stop_supervised(ServerWorker)
  end

  test "preserves active container tracking across intermediate refresh while absent and resumes when rebuilt container appears" do
    profile =
      Profile.new(%{
        host_pattern: "gap-rebuild-server",
        host_name: "10.0.0.100",
        user: "root",
        port: 22
      })

    test_pid = self()
    chan_counter = :counters.new(1, [])

    Mock
    |> expect(:connect, fn "10.0.0.100", 22, _ -> {:ok, :conn_gap} end)
    |> stub(:open_channel, fn :conn_gap ->
      :counters.add(chan_counter, 1, 1)
      {:ok, :"gap_ch_#{:counters.get(chan_counter, 1)}"}
    end)
    |> stub(:exec, fn :conn_gap, chan, cmd ->
      cond do
        String.contains?(cmd, "===DOCKER===") -> send(test_pid, {:list_opened, chan})
        String.contains?(cmd, "docker logs") -> send(test_pid, {:logs_opened, chan, cmd})
        true -> :ok
      end

      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock, enable_events: false, enable_metrics: false, log_debounce_delay: 0}}
      )

    assert_receive {:list_opened, list_ch1}, 1000

    ps1 =
      "{\"ID\":\"web_v1\",\"Names\":\"web\",\"Image\":\"web:1\",\"Status\":\"Up\",\"State\":\"running\"}\n" <>
        "{\"ID\":\"db_1\",\"Names\":\"db\",\"Image\":\"pg\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(worker_pid, {:ssh_cm, :conn_gap, {:data, list_ch1, 0, ps1}})
    send(worker_pid, {:ssh_cm, :conn_gap, {:closed, list_ch1}})
    assert_receive {:status_updated, "gap-rebuild-server", :connected}, 1000

    :ok = GenServer.call(worker_pid, {:stream_container_logs, "web_v1"})
    assert_receive {:logs_opened, _, cmd1}, 1000
    assert cmd1 =~ "web_v1"

    # Intermediate refresh while `web` is destroyed and still building (only `db` present)
    GenServer.cast(worker_pid, :refresh_containers)
    assert_receive {:list_opened, list_ch2}, 1000

    ps_gap =
      "{\"ID\":\"db_1\",\"Names\":\"db\",\"Image\":\"pg\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(worker_pid, {:ssh_cm, :conn_gap, {:data, list_ch2, 0, ps_gap}})
    send(worker_pid, {:ssh_cm, :conn_gap, {:closed, list_ch2}})
    Process.sleep(30)

    # Subsequent refresh once `web_v2` is up must still match by name and broadcast real old_id
    GenServer.cast(worker_pid, :refresh_containers)
    assert_receive {:list_opened, list_ch3}, 1000

    ps_after =
      "{\"ID\":\"web_v2\",\"Names\":\"web\",\"Image\":\"web:2\",\"Status\":\"Up\",\"State\":\"running\"}\n" <>
        "{\"ID\":\"db_1\",\"Names\":\"db\",\"Image\":\"pg\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(worker_pid, {:ssh_cm, :conn_gap, {:data, list_ch3, 0, ps_after}})
    send(worker_pid, {:ssh_cm, :conn_gap, {:closed, list_ch3}})

    assert_receive {:container_rebuilt, "gap-rebuild-server", "web", "web_v1", "web_v2"}, 1000
    assert_receive {:logs_opened, _, cmd2}, 1000
    assert cmd2 =~ "web_v2"

    stop_supervised(ServerWorker)
  end

  test "follows renamed redeployed container via Docker service labels on destroy-then-start and blue-green switchover" do
    profile =
      Profile.new(%{
        host_pattern: "label-redeploy-server",
        host_name: "10.0.0.101",
        user: "root",
        port: 22
      })

    test_pid = self()
    chan_counter = :counters.new(1, [])

    Mock
    |> expect(:connect, fn "10.0.0.101", 22, _ -> {:ok, :conn_lbl} end)
    |> stub(:open_channel, fn :conn_lbl ->
      :counters.add(chan_counter, 1, 1)
      {:ok, :"lbl_ch_#{:counters.get(chan_counter, 1)}"}
    end)
    |> stub(:exec, fn :conn_lbl, chan, cmd ->
      cond do
        String.contains?(cmd, "===DOCKER===") -> send(test_pid, {:list_opened, chan})
        String.contains?(cmd, "docker events") -> send(test_pid, {:events_opened, chan})
        String.contains?(cmd, "docker logs") -> send(test_pid, {:logs_opened, chan, cmd})
        true -> :ok
      end

      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock, enable_events: true, enable_metrics: false, log_debounce_delay: 0}}
      )

    assert_receive {:list_opened, list_ch1}, 1000

    ps1 =
      "{\"ID\":\"app_1\",\"Names\":\"myapp-abc111\",\"Image\":\"app:1\",\"Status\":\"Up\",\"State\":\"running\",\"Labels\":\"com.docker.compose.project=prod,com.docker.compose.service=web\"}\n"

    send(worker_pid, {:ssh_cm, :conn_lbl, {:data, list_ch1, 0, ps1}})
    send(worker_pid, {:ssh_cm, :conn_lbl, {:closed, list_ch1}})
    assert_receive {:events_opened, ev_ch}, 1000

    :ok = GenServer.call(worker_pid, {:stream_container_logs, "app_1"})
    assert_receive {:logs_opened, _, cmd1}, 1000
    assert cmd1 =~ "app_1"

    # Case 1: destroy old, then start new with different name but same compose labels
    send(
      worker_pid,
      {:ssh_cm, :conn_lbl,
       {:data, ev_ch, 0,
        "{\"status\":\"destroy\",\"id\":\"app_1\",\"Actor\":{\"Attributes\":{\"name\":\"myapp-abc111\",\"com.docker.compose.project\":\"prod\",\"com.docker.compose.service\":\"web\"}}}\n"}}
    )

    send(
      worker_pid,
      {:ssh_cm, :conn_lbl,
       {:data, ev_ch, 0,
        "{\"status\":\"start\",\"id\":\"app_2\",\"Actor\":{\"Attributes\":{\"name\":\"myapp-def222\",\"com.docker.compose.project\":\"prod\",\"com.docker.compose.service\":\"web\"}}}\n"}}
    )

    assert_receive {:container_rebuilt, "label-redeploy-server", "myapp-def222", "app_1",
                    "app_2"},
                   1000

    assert_receive {:list_opened, list_ch2}, 1000

    ps2 =
      "{\"ID\":\"app_2\",\"Names\":\"myapp-def222\",\"Image\":\"app:2\",\"Status\":\"Up\",\"State\":\"running\",\"Labels\":\"com.docker.compose.project=prod,com.docker.compose.service=web\"}\n"

    send(worker_pid, {:ssh_cm, :conn_lbl, {:data, list_ch2, 0, ps2}})
    send(worker_pid, {:ssh_cm, :conn_lbl, {:closed, list_ch2}})
    assert_receive {:logs_opened, _, cmd2}, 1000
    assert cmd2 =~ "app_2"

    # Case 2: Blue-green redeploy — app_3 starts BEFORE app_2 is destroyed
    send(
      worker_pid,
      {:ssh_cm, :conn_lbl,
       {:data, ev_ch, 0,
        "{\"status\":\"start\",\"id\":\"app_3\",\"Actor\":{\"Attributes\":{\"name\":\"myapp-ghi333\",\"com.docker.compose.project\":\"prod\",\"com.docker.compose.service\":\"web\"}}}\n"}}
    )

    # While app_2 is still running, must NOT prematurely switch away
    refute_receive {:container_rebuilt, "label-redeploy-server", "myapp-ghi333", _, _}, 50

    assert_receive {:list_opened, list_ch3}, 1000

    ps3 =
      ps2 <>
        "{\"ID\":\"app_3\",\"Names\":\"myapp-ghi333\",\"Image\":\"app:3\",\"Status\":\"Up\",\"State\":\"running\",\"Labels\":\"com.docker.compose.project=prod,com.docker.compose.service=web\"}\n"

    send(worker_pid, {:ssh_cm, :conn_lbl, {:data, list_ch3, 0, ps3}})
    send(worker_pid, {:ssh_cm, :conn_lbl, {:closed, list_ch3}})

    # Now old app_2 is destroyed -> blue-green switchover immediately transitions to running app_3
    send(
      worker_pid,
      {:ssh_cm, :conn_lbl,
       {:data, ev_ch, 0,
        "{\"status\":\"destroy\",\"id\":\"app_2\",\"Actor\":{\"Attributes\":{\"name\":\"myapp-def222\",\"com.docker.compose.project\":\"prod\",\"com.docker.compose.service\":\"web\"}}}\n"}}
    )

    assert_receive {:container_rebuilt, "label-redeploy-server", "myapp-ghi333", "app_2",
                    "app_3"},
                   1000

    assert_receive {:logs_opened, _, cmd3}, 1000
    assert cmd3 =~ "app_3"

    stop_supervised(ServerWorker)
  end

  test "does not hijack focus or clear sibling logs when compose scale > 1 replica restarts while active replica is exited" do
    profile =
      Profile.new(%{
        host_pattern: "compose-scale-server",
        host_name: "10.0.0.102",
        user: "root",
        port: 22
      })

    test_pid = self()
    chan_counter = :counters.new(1, [])

    Mock
    |> expect(:connect, fn "10.0.0.102", 22, _ -> {:ok, :conn_scale} end)
    |> stub(:open_channel, fn :conn_scale ->
      :counters.add(chan_counter, 1, 1)
      {:ok, :"scale_ch_#{:counters.get(chan_counter, 1)}"}
    end)
    |> stub(:exec, fn :conn_scale, chan, cmd ->
      cond do
        String.contains?(cmd, "===DOCKER===") -> send(test_pid, {:list_opened, chan})
        String.contains?(cmd, "docker events") -> send(test_pid, {:events_opened, chan})
        String.contains?(cmd, "docker logs") -> send(test_pid, {:logs_opened, chan, cmd})
        true -> :ok
      end

      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    sibling_source = "compose-scale-server/worker_2"
    Caudata.LogStore.clear_logs(sibling_source)
    Caudata.LogStore.append_logs(sibling_source, ["sibling existing log"])
    :sys.get_state(Caudata.LogStore)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock, enable_events: true, enable_metrics: false, log_debounce_delay: 0}}
      )

    assert_receive {:list_opened, list_ch1}, 1000

    ps =
      "{\"ID\":\"worker_1\",\"Names\":\"proj-worker-1\",\"Image\":\"app:1\",\"Status\":\"Exited (1)\",\"State\":\"exited\",\"Labels\":\"com.docker.compose.project=proj,com.docker.compose.service=worker\"}\n" <>
        "{\"ID\":\"worker_2\",\"Names\":\"proj-worker-2\",\"Image\":\"app:1\",\"Status\":\"Up\",\"State\":\"running\",\"Labels\":\"com.docker.compose.project=proj,com.docker.compose.service=worker\"}\n"

    send(worker_pid, {:ssh_cm, :conn_scale, {:data, list_ch1, 0, ps}})
    send(worker_pid, {:ssh_cm, :conn_scale, {:closed, list_ch1}})
    assert_receive {:events_opened, ev_ch}, 1000

    # User is viewing the exited worker_1 replica
    :ok = GenServer.call(worker_pid, {:stream_container_logs, "worker_1"})
    assert_receive {:logs_opened, _, cmd1}, 1000
    assert cmd1 =~ "worker_1"

    # Sibling worker_2 emits a start event -> must NOT hijack focus off worker_1 or clear worker_2 logs
    send(
      worker_pid,
      {:ssh_cm, :conn_scale,
       {:data, ev_ch, 0,
        "{\"status\":\"start\",\"id\":\"worker_2\",\"Actor\":{\"Attributes\":{\"name\":\"proj-worker-2\",\"com.docker.compose.project\":\"proj\",\"com.docker.compose.service\":\"worker\"}}}\n"}}
    )

    assert_receive {:list_opened, list_ch2}, 1000
    send(worker_pid, {:ssh_cm, :conn_scale, {:data, list_ch2, 0, ps}})
    send(worker_pid, {:ssh_cm, :conn_scale, {:closed, list_ch2}})

    refute_receive {:container_rebuilt, "compose-scale-server", _, _, _}, 100
    assert :sys.get_state(worker_pid).active_container_id == "worker_1"
    assert length(Caudata.LogStore.get_snapshot(sibling_source)) == 1

    stop_supervised(ServerWorker)
  end

  test "health check keeps SSH connection alive when probe hits non-fatal {:open_error, ...}" do
    profile =
      Profile.new(%{
        host_pattern: "hc-open-err-server",
        host_name: "10.0.0.103",
        user: "root",
        port: 22
      })

    test_pid = self()

    Mock
    |> expect(:connect, 1, fn "10.0.0.103", 22, _ -> {:ok, :conn_hc} end)
    |> expect(:open_channel, fn :conn_hc ->
      send(test_pid, :list_opened)
      {:ok, :list_ch}
    end)
    |> expect(:exec, fn :conn_hc, :list_ch, _cmd -> :ok end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    Phoenix.PubSub.subscribe(Caudata.PubSub, "servers")

    {:ok, worker_pid} =
      start_supervised({ServerWorker, {profile, ssh_client: Mock, enable_events: false}})

    assert_receive {:status_updated, "hc-open-err-server", :connecting}, 1000
    assert_receive :list_opened, 1000
    send(worker_pid, {:ssh_cm, :conn_hc, {:closed, :list_ch}})
    assert_receive {:status_updated, "hc-open-err-server", :connected}, 1000

    send(
      worker_pid,
      {:health_check_result, :conn_hc, {:error, {:open_error, 2, ~c"no more sessions", ~c""}}}
    )

    refute_receive {:status_updated, "hc-open-err-server", :connecting}, 100
    assert ServerWorker.get_status(worker_pid) == :connected

    stop_supervised(ServerWorker)
  end

  test "auto-restarts metrics and batch container_stats channels on unexpected close and falls back to legacy stats when batch exits 0 immediately" do
    profile =
      Profile.new(%{
        host_pattern: "telemetry-restart-server",
        host_name: "10.0.0.104",
        user: "root",
        port: 22
      })

    test_pid = self()
    chan_counter = :counters.new(1, [])

    Mock
    |> expect(:connect, 1, fn "10.0.0.104", 22, _ -> {:ok, :conn_tel} end)
    |> stub(:open_channel, fn :conn_tel ->
      :counters.add(chan_counter, 1, 1)
      {:ok, :"tel_ch_#{:counters.get(chan_counter, 1)}"}
    end)
    |> stub(:exec, fn :conn_tel, chan, cmd ->
      cond do
        String.contains?(cmd, "===DOCKER===") ->
          send(test_pid, {:list_opened, chan})

        String.contains?(cmd, "caudata-batch-stats") ->
          send(test_pid, {:batch_stats_opened, chan})

        String.contains?(cmd, "docker stats") ->
          send(test_pid, {:legacy_stats_opened, chan, cmd})

        String.contains?(cmd, "METRICS:") ->
          send(test_pid, {:metrics_opened, chan})

        String.contains?(cmd, "docker logs") ->
          send(test_pid, {:logs_opened, chan})

        true ->
          :ok
      end

      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock,
          enable_events: false,
          enable_metrics: true,
          log_debounce_delay: 0,
          stats_debounce_delay: 0,
          metrics_reconnect_delay: 40,
          container_stats_reconnect_delay: 40}}
      )

    assert_receive {:list_opened, list_ch}, 1000

    ps =
      "{\"ID\":\"c_mac\",\"Names\":\"web\",\"Image\":\"nginx\",\"Status\":\"Up\",\"State\":\"running\"}\n"

    send(worker_pid, {:ssh_cm, :conn_tel, {:data, list_ch, 0, ps}})
    send(worker_pid, {:ssh_cm, :conn_tel, {:closed, list_ch}})

    assert_receive {:metrics_opened, met_ch1}, 1000
    assert_receive {:batch_stats_opened, batch_ch1}, 1000

    :ok = GenServer.call(worker_pid, {:stream_container_logs, "c_mac"})
    assert_receive {:logs_opened, _}, 1000

    # 1. Metrics channel closes unexpectedly -> auto-restarts
    send(worker_pid, {:ssh_cm, :conn_tel, {:closed, met_ch1}})
    assert_receive {:metrics_opened, met_ch2}, 1000
    assert met_ch2 != met_ch1

    # 2. Batch stats channel closes with non-zero exit -> auto-restarts batch stats
    send(worker_pid, {:ssh_cm, :conn_tel, {:exit_status, batch_ch1, 1}})
    send(worker_pid, {:ssh_cm, :conn_tel, {:closed, batch_ch1}})
    assert_receive {:batch_stats_opened, batch_ch2}, 1000
    assert batch_ch2 != batch_ch1

    # 3. Batch stats exits 0 immediately (e.g. macOS with no /sys/fs/cgroup) -> marks unsupported and falls back to legacy docker stats
    send(worker_pid, {:ssh_cm, :conn_tel, {:exit_status, batch_ch2, 0}})
    send(worker_pid, {:ssh_cm, :conn_tel, {:closed, batch_ch2}})
    assert_receive {:legacy_stats_opened, _legacy_ch, legacy_cmd}, 1000
    assert legacy_cmd =~ "c_mac"
    assert :sys.get_state(worker_pid).batch_stats_unsupported == true

    stop_supervised(ServerWorker)
  end

  test "refresh during idle grace period does not flip telemetry_paused early, and services_changed stays paused when idle" do
    profile =
      Profile.new(%{
        host_pattern: "idle-grace-server",
        host_name: "10.0.0.105",
        user: "root",
        port: 22
      })

    test_pid = self()
    chan_counter = :counters.new(1, [])

    Mock
    |> expect(:connect, 1, fn "10.0.0.105", 22, _ -> {:ok, :conn_grace} end)
    |> stub(:open_channel, fn :conn_grace ->
      :counters.add(chan_counter, 1, 1)
      {:ok, :"grace_ch_#{:counters.get(chan_counter, 1)}"}
    end)
    |> stub(:exec, fn :conn_grace, chan, cmd ->
      cond do
        String.contains?(cmd, "===DOCKER===") -> send(test_pid, {:list_opened, chan})
        String.contains?(cmd, "METRICS:") -> send(test_pid, {:metrics_opened, chan})
        String.contains?(cmd, "caudata-batch-stats") -> send(test_pid, {:stats_opened, chan})
        true -> :ok
      end

      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, worker_pid} =
      start_supervised(
        {ServerWorker,
         {profile,
          ssh_client: Mock, enable_events: false, enable_metrics: true, stats_debounce_delay: 0}}
      )

    assert_receive {:list_opened, list_ch1}, 1000
    send(worker_pid, {:ssh_cm, :conn_grace, {:closed, list_ch1}})
    assert_receive {:metrics_opened, _}, 1000
    assert_receive {:stats_opened, _}, 1000

    # Switch away: inside 60s grace window (is_active: false, telemetry_paused: false)
    ServerWorker.set_active(worker_pid, false)
    Process.sleep(20)
    assert :sys.get_state(worker_pid).telemetry_paused == false

    # A refresh during the grace period must NOT prematurely flip telemetry_paused to true
    GenServer.cast(worker_pid, :refresh_containers)
    assert_receive {:list_opened, list_ch2}, 1000
    send(worker_pid, {:ssh_cm, :conn_grace, {:closed, list_ch2}})
    Process.sleep(20)
    assert :sys.get_state(worker_pid).telemetry_paused == false

    # Once actually idle, changing enabled_services must NOT reopen container stats
    send(worker_pid, :enter_idle)
    Process.sleep(20)
    assert :sys.get_state(worker_pid).telemetry_paused == true

    GenServer.cast(
      worker_pid,
      {:update_profile, %{profile | enabled_services: ["systemd:nginx.service"]}}
    )

    refute_receive {:stats_opened, _}, 100
    assert :sys.get_state(worker_pid).container_stats_channel_id == nil

    stop_supervised(ServerWorker)
  end
end
