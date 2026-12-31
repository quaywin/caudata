defmodule Caudata.SSH.ConnectionPoolTest do
  use ExUnit.Case, async: false
  import Mox
  alias Caudata.Profile
  alias Caudata.SSH.ConnectionPool
  alias Caudata.SSHClient.Mock

  setup :verify_on_exit!

  setup do
    set_mox_global()

    profile =
      Profile.new(%{
        host_pattern: "pool-test-server",
        host_name: "10.0.0.100",
        user: "root",
        port: 22
      })

    {:ok, profile: profile}
  end

  test "acquires and releases channels on a primary connection", %{profile: profile} do
    test_pid = self()

    Mock
    |> expect(:open_channel, fn :primary_conn ->
      send(test_pid, :opened_ch_1)
      {:ok, :chan_1}
    end)
    |> expect(:close_channel, fn :primary_conn, :chan_1 ->
      send(test_pid, :closed_ch_1)
      :ok
    end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        primary_conn: :primary_conn,
        max_channels_per_conn: 3
      )

    assert {:ok, :primary_conn, :chan_1} = ConnectionPool.acquire_channel(pool)
    assert_receive :opened_ch_1, 500

    status = ConnectionPool.get_status(pool)
    assert status.connection_count == 1
    assert [%{conn_ref: :primary_conn, active_channels: 1, is_primary: true}] = status.connections

    assert :ok = ConnectionPool.release_channel(pool, :primary_conn, :chan_1)
    assert_receive :closed_ch_1, 500

    status = ConnectionPool.get_status(pool)
    assert [%{conn_ref: :primary_conn, active_channels: 0, is_primary: true}] = status.connections

    GenServer.stop(pool)
  end

  test "automatically scales to a new connection when max channels reached", %{profile: profile} do
    test_pid = self()

    # Connection 1: Connect + 2 channels
    Mock
    |> expect(:connect, fn "10.0.0.100", 22, _ ->
      send(test_pid, :connected_conn_1)
      {:ok, :conn_1}
    end)
    |> expect(:open_channel, fn :conn_1 -> {:ok, :chan_1} end)
    |> expect(:open_channel, fn :conn_1 -> {:ok, :chan_2} end)

    # Connection 2: Connect + 1 channel (since max_channels_per_conn: 2)
    Mock
    |> expect(:connect, fn "10.0.0.100", 22, _ ->
      send(test_pid, :connected_conn_2)
      {:ok, :conn_2}
    end)
    |> expect(:open_channel, fn :conn_2 -> {:ok, :chan_3} end)

    # Closing channels & secondary connection
    Mock
    |> expect(:close_channel, fn :conn_2, :chan_3 -> :ok end)
    |> expect(:close, fn :conn_2 ->
      send(test_pid, :closed_conn_2)
      :ok
    end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        max_channels_per_conn: 2
      )

    # 1. First channel -> triggers conn_1
    assert {:ok, :conn_1, :chan_1} = ConnectionPool.acquire_channel(pool)
    assert_receive :connected_conn_1, 500

    # 2. Second channel -> reuses conn_1 (capacity: 2/2)
    assert {:ok, :conn_1, :chan_2} = ConnectionPool.acquire_channel(pool)

    status = ConnectionPool.get_status(pool)
    assert status.connection_count == 1
    assert [%{conn_ref: :conn_1, active_channels: 2}] = status.connections

    # 3. Third channel -> conn_1 is full, scales up to conn_2!
    assert {:ok, :conn_2, :chan_3} = ConnectionPool.acquire_channel(pool)
    assert_receive :connected_conn_2, 500

    status = ConnectionPool.get_status(pool)
    assert status.connection_count == 2

    assert [
             %{conn_ref: :conn_1, active_channels: 2, is_primary: true},
             %{conn_ref: :conn_2, active_channels: 1, is_primary: false}
           ] = status.connections

    # 4. Release chan_3 on conn_2 -> secondary conn_2 becomes idle and closes
    assert :ok = ConnectionPool.release_channel(pool, :conn_2, :chan_3)
    assert_receive :closed_conn_2, 500

    status = ConnectionPool.get_status(pool)
    assert status.connection_count == 1
    assert [%{conn_ref: :conn_1, active_channels: 2, is_primary: true}] = status.connections

    GenServer.stop(pool)
  end

  test "automatically cleans up channels when caller process dies", %{profile: profile} do
    Mock
    |> expect(:open_channel, fn :primary_conn -> {:ok, :chan_leak_test} end)
    |> expect(:close_channel, fn :primary_conn, :chan_leak_test -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        primary_conn: :primary_conn,
        max_channels_per_conn: 5
      )

    test_pid = self()

    # Spawn a task that acquires a channel and holds it
    task =
      Task.async(fn ->
        {:ok, :primary_conn, :chan_leak_test} = ConnectionPool.acquire_channel(pool)
        send(test_pid, :channel_acquired)
        Process.sleep(5000)
      end)

    assert_receive :channel_acquired, 500

    status = ConnectionPool.get_status(pool)
    assert [%{conn_ref: :primary_conn, active_channels: 1}] = status.connections

    # Kill the task process unexpectedly
    Task.shutdown(task, :brutal_kill)

    # Allow pool to handle :DOWN message
    Process.sleep(50)

    # Active channels should be automatically back to 0
    status = ConnectionPool.get_status(pool)
    assert [%{conn_ref: :primary_conn, active_channels: 0}] = status.connections

    GenServer.stop(pool)
  end

  test "purges broken connection from pool when released with :error status", %{profile: profile} do
    Mock
    |> expect(:close, fn :bad_conn -> :ok end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        primary_conn: :bad_conn,
        max_channels_per_conn: 5
      )

    status = ConnectionPool.get_status(pool)
    assert status.connection_count == 1

    lease_ref = make_ref()
    # Checkout and release with status: :error
    ConnectionPool.release_connection(pool, :bad_conn, lease_ref, :error)

    # Broken connection should be purged
    status = ConnectionPool.get_status(pool)
    assert status.connection_count == 0

    GenServer.stop(pool)
  end

  test "update_profile updates profile in pool", %{profile: profile} do
    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        max_channels_per_conn: 5
      )

    updated_profile = %{profile | host_name: "new.host.internal"}
    assert :ok = ConnectionPool.update_profile(pool, updated_profile)

    GenServer.stop(pool)
  end

  test "suspend and resume reject new checkouts while disconnected and close late connections", %{
    profile: profile
  } do
    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.100", 22, _ ->
      send(test_pid, :connect_started)

      receive do
        :finish_connect -> {:ok, :late_conn}
      after
        200 -> {:ok, :late_conn}
      end
    end)
    |> expect(:close, fn :late_conn ->
      send(test_pid, :closed_late_conn)
      :ok
    end)
    |> expect(:connect, fn "10.0.0.100", 22, _ ->
      {:ok, :resumed_conn}
    end)
    |> expect(:open_channel, fn :resumed_conn -> {:ok, :resumed_chan} end)
    |> stub(:close_channel, fn _conn, _chan -> :ok end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        max_channels_per_conn: 5
      )

    # Start async checkout that blocks in connect
    waiter = Task.async(fn -> ConnectionPool.checkout_connection(pool) end)
    assert_receive :connect_started, 500

    # Pool remains responsive (non-blocking) while connect is in flight!
    status = ConnectionPool.get_status(pool)
    assert status.connection_count == 0

    # Suspending rejects the pending waiter immediately and marks pool suspended
    assert :ok = ConnectionPool.suspend(pool)
    assert {:error, :pool_suspended} = Task.await(waiter, 500)
    assert {:error, :pool_suspended} = ConnectionPool.checkout_connection(pool)

    # Late connection finishing after suspend is closed automatically
    assert_receive :closed_late_conn, 500

    # Resuming allows new acquisitions again
    assert :ok = ConnectionPool.resume(pool)
    assert {:ok, :resumed_conn, :resumed_chan} = ConnectionPool.acquire_channel(pool)

    GenServer.stop(pool)
  end

  test "concurrent checkouts share a single pending connect up to max_channels_per_conn", %{
    profile: profile
  } do
    test_pid = self()

    Mock
    |> expect(:connect, 1, fn "10.0.0.100", 22, _ ->
      send(test_pid, :single_connect)
      Process.sleep(60)
      {:ok, :shared_conn}
    end)
    |> stub(:close, fn _conn -> :ok end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        max_channels_per_conn: 3
      )

    tasks =
      Enum.map(1..3, fn _ ->
        Task.async(fn -> ConnectionPool.checkout_connection(pool, test_pid) end)
      end)

    results = Enum.map(tasks, &Task.await(&1, 1000))
    assert Enum.all?(results, &match?({:ok, :shared_conn, _lease}, &1))
    assert_received :single_connect

    status = ConnectionPool.get_status(pool)
    assert status.connection_count == 1
    assert [%{conn_ref: :shared_conn, active_channels: 3}] = status.connections

    Enum.each(results, fn {:ok, conn_ref, lease_ref} ->
      assert :ok = ConnectionPool.release_connection(pool, conn_ref, lease_ref)
    end)

    GenServer.stop(pool)
  end

  test "closes connection opened by in-flight task if pool terminates before connect finishes", %{
    profile: profile
  } do
    test_pid = self()

    Mock
    |> expect(:connect, fn "10.0.0.100", 22, _ ->
      send(test_pid, :in_flight_connect_started)
      Process.sleep(80)
      {:ok, :orphaned_conn}
    end)
    |> expect(:close, fn :orphaned_conn ->
      send(test_pid, :closed_orphaned_conn)
      :ok
    end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        max_channels_per_conn: 2
      )

    waiter = Task.async(fn -> ConnectionPool.checkout_connection(pool, test_pid) end)
    assert_receive :in_flight_connect_started, 500

    GenServer.stop(pool)
    assert {:error, :pool_closed} = Task.await(waiter, 500)
    assert_receive :closed_orphaned_conn, 500
  end

  test "periodic health check purges dead pooled connection when enabled", %{profile: profile} do
    test_pid = self()

    Mock
    |> expect(:open_channel, fn :stale_pool_conn ->
      {:error, :closed}
    end)
    |> expect(:close, fn :stale_pool_conn ->
      send(test_pid, :purged_stale_pool_conn)
      :ok
    end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        primary_conn: :stale_pool_conn,
        health_check_interval: 40
      )

    assert_receive :purged_stale_pool_conn, 1000
    status = ConnectionPool.get_status(pool)
    assert status.connection_count == 0

    GenServer.stop(pool)
  end

  test "set_primary_conn places new primary at head without reversing existing connections", %{
    profile: profile
  } do
    counter = :counters.new(1, [])

    Mock
    |> expect(:connect, 2, fn _, _, _ ->
      :counters.add(counter, 1, 1)
      n = :counters.get(counter, 1)
      {:ok, :"sec_#{n}"}
    end)
    |> expect(:open_channel, 2, fn
      :sec_1 -> {:ok, :ch_1}
      :sec_2 -> {:ok, :ch_2}
    end)
    |> expect(:close_channel, 2, fn _, _ -> :ok end)
    |> expect(:close, 3, fn _ -> :ok end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        max_channels_per_conn: 1
      )

    {:ok, :sec_1, :ch_1} = ConnectionPool.acquire_channel(pool)
    {:ok, :sec_2, :ch_2} = ConnectionPool.acquire_channel(pool)

    # Now set a new primary conn while sec_1 and sec_2 exist in order [sec_1, sec_2]
    assert :ok = ConnectionPool.set_primary_conn(pool, :new_primary)

    status = ConnectionPool.get_status(pool)

    assert Enum.map(status.connections, &{&1.conn_ref, &1.is_primary}) == [
             {:new_primary, true},
             {:sec_1, false},
             {:sec_2, false}
           ]

    GenServer.stop(pool)
  end

  test "cleans up caller_monitors when a pooled connection dies", %{profile: profile} do
    Mock
    |> expect(:open_channel, fn :conn_drop -> {:ok, :ch_drop} end)
    |> expect(:close, fn :conn_drop -> :ok end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        primary_conn: :conn_drop,
        max_channels_per_conn: 5
      )

    {:ok, :conn_drop, :ch_drop} = ConnectionPool.acquire_channel(pool, self())
    assert map_size(:sys.get_state(pool).caller_monitors) == 1

    # Purge dead connection
    ConnectionPool.release_connection(
      pool,
      :conn_drop,
      elem(hd(Map.keys(:sys.get_state(pool).active_leases)), 1),
      :error
    )

    pool_state = :sys.get_state(pool)
    assert pool_state.active_leases == %{}
    assert pool_state.caller_monitors == %{}

    GenServer.stop(pool)
  end

  test "health check and acquire_channel keep connection alive on non-fatal {:open_error, ...}",
       %{profile: profile} do
    Mock
    |> expect(:open_channel, 2, fn :busy_conn ->
      {:error, {:open_error, 2, ~c"no more sessions", ~c""}}
    end)
    |> expect(:close, 1, fn :busy_conn -> :ok end)

    {:ok, pool} =
      ConnectionPool.start_link(
        profile: profile,
        ssh_client: Mock,
        primary_conn: :busy_conn,
        max_channels_per_conn: 5
      )

    # acquire_channel hitting MaxSessions must NOT close or purge :busy_conn
    assert {:error, {:open_error, 2, ~c"no more sessions", ~c""}} =
             ConnectionPool.acquire_channel(pool)

    assert ConnectionPool.get_status(pool).connection_count == 1

    # probe_connection treats {:open_error, ...} as alive (:ok)
    assert :ok = Caudata.SSHClient.probe_connection(Mock, :busy_conn)

    # Even if a :pool_health_check_result arrives with {:open_error, ...}, connection stays in pool
    send(
      pool,
      {:pool_health_check_result, :busy_conn,
       {:error, {:open_error, 2, ~c"no more sessions", ~c""}}}
    )

    assert ConnectionPool.get_status(pool).connection_count == 1

    GenServer.stop(pool)
  end
end
