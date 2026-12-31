defmodule Caudata.ShellTest do
  use ExUnit.Case, async: true

  alias Caudata.Shell

  describe "quote_arg/1" do
    test "prevents command substitution, parameter expansion, and quote breaking" do
      dangerous = ~S|/tmp/a'b"c$(whoami)`id`;echo $HOME\test|
      quoted = Shell.quote_arg(dangerous)

      {out, 0} = System.cmd("sh", ["-c", "printf '%s' #{quoted}"])
      assert out == dangerous
    end

    test "handles nil and empty strings" do
      assert Shell.quote_arg(nil) == "''"
      assert Shell.quote_arg("") == "''"
    end
  end

  describe "wrap_sudo/2 and wrap_supervised_sudo/2" do
    test "executes wrapped commands cleanly without syntax errors across special passwords" do
      tmp_dir = Path.join(System.tmp_dir!(), "caudata-pw-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      fake_sudo = Path.join(tmp_dir, "sudo")
      File.write!(fake_sudo, "#!/bin/sh\nexit 1\n")
      File.chmod!(fake_sudo, 0o755)
      env = [{"PATH", "#{tmp_dir}:#{System.get_env("PATH")}"}]

      cmd = "echo ok"

      for password <- [
            nil,
            "",
            "simple",
            "my$pass",
            "my\"pass",
            "my'pass",
            "my\\pass",
            "my`pass",
            "my;pass",
            "my pass"
          ] do
        wrapped = Shell.wrap_sudo(cmd, password)
        assert String.starts_with?(wrapped, "exec sh -c \"")
        {out, status} = System.cmd("sh", ["-c", wrapped], env: env, stderr_to_stdout: true)
        refute out =~ "syntax error"
        assert is_integer(status)

        supervised = Shell.wrap_supervised_sudo(cmd, password)
        assert String.starts_with?(supervised, "exec sh -c \"")

        {s_out, s_status} =
          System.cmd("sh", ["-c", "#{supervised} </dev/null"], env: env, stderr_to_stdout: true)

        refute s_out =~ "syntax error"
        assert is_integer(s_status)
      end
    end

    test "wrap_supervised_sudo keeps batch_script well below Linux MAX_ARG_STRLEN" do
      script =
        Caudata.ContainerStats.batch_script([
          "systemd:nginx.service",
          "launchd:com.example.worker"
        ])

      assert byte_size(Shell.wrap_supervised_sudo(script, nil)) < 65_536
      assert byte_size(Shell.wrap_supervised_sudo(script, "s3cr3t'pw$with\"chars")) < 65_536
    end

    test "wrap_supervised_sudo skips sudo completely when already root (id -u = 0)" do
      tmp_dir = Path.join(System.tmp_dir!(), "caudata-root-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      fake_id = Path.join(tmp_dir, "id")
      fake_sudo = Path.join(tmp_dir, "sudo")
      marker = Path.join(tmp_dir, "sudo_called")

      File.write!(fake_id, "#!/bin/sh\necho 0\n")
      File.write!(fake_sudo, "#!/bin/sh\necho called > #{Shell.quote_arg(marker)}\nexit 99\n")
      File.chmod!(fake_id, 0o755)
      File.chmod!(fake_sudo, 0o755)

      wrapped = Shell.wrap_supervised_sudo("printf 'as-root'", "unused-pw")
      env = [{"PATH", "#{tmp_dir}:#{System.get_env("PATH")}"}]

      {out, 0} =
        System.cmd("sh", ["-c", "#{wrapped} </dev/null"], env: env, stderr_to_stdout: true)

      assert out == "as-root"
      refute File.exists?(marker)
    end

    test "wrap_supervised_sudo preserves quoted arguments and exits cleanly" do
      quoted_arg = Shell.quote_arg("hello $USER $(whoami) 'world'")
      wrapped = Shell.wrap_supervised_sudo("printf '%s' #{quoted_arg}", nil)
      {out, 0} = System.cmd("sh", ["-c", "#{wrapped} </dev/null"], stderr_to_stdout: true)
      assert out == "hello $USER $(whoami) 'world'"
    end

    test "wrap_supervised preserves quoted arguments and exits cleanly" do
      quoted_arg = Shell.quote_arg("hello $USER $(whoami) 'world'")
      wrapped = Shell.wrap_supervised("printf '%s' #{quoted_arg}")
      {out, 0} = System.cmd("sh", ["-c", "#{wrapped} </dev/null"], stderr_to_stdout: true)
      assert out == "hello $USER $(whoami) 'world'"
    end

    test "wrap_supervised terminates silent child when stdin closes (simulating SSH drop)" do
      pid_file =
        Path.join(System.tmp_dir!(), "caudata-watchdog-#{System.unique_integer([:positive])}.pid")

      on_exit(fn -> File.rm(pid_file) end)

      cmd = "echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30"
      wrapped = Shell.wrap_supervised(cmd)
      assert_killed_on_stdin_close(System.find_executable("sh"), wrapped, pid_file)
    end

    test "wrap_supervised_sudo works through fish login shell and terminates child on stdin close" do
      case System.find_executable("fish") do
        nil ->
          :ok

        fish_path ->
          pid_file =
            Path.join(System.tmp_dir!(), "caudata-fish-#{System.unique_integer([:positive])}.pid")

          on_exit(fn -> File.rm(pid_file) end)

          cmd = "echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30"
          wrapped = Shell.wrap_supervised_sudo(cmd, nil)
          assert_killed_on_stdin_close(fish_path, wrapped, pid_file, fake_nopass_sudo_env())
      end
    end

    test "wrap_supervised_sudo works through dash and terminates child on stdin close" do
      case System.find_executable("dash") do
        nil ->
          :ok

        dash_path ->
          pid_file =
            Path.join(System.tmp_dir!(), "caudata-dash-#{System.unique_integer([:positive])}.pid")

          on_exit(fn -> File.rm(pid_file) end)

          cmd = "echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30"
          wrapped = Shell.wrap_supervised_sudo(cmd, nil)
          assert_killed_on_stdin_close(dash_path, wrapped, pid_file, fake_nopass_sudo_env())
      end
    end

    test "wrap_supervised_sudo under dash with timeout closes promptly and cleans up watchdog" do
      case System.find_executable("dash") do
        nil ->
          :ok

        dash_path ->
          tmp_dir =
            Path.join(System.tmp_dir!(), "caudata-dash-to-#{System.unique_integer([:positive])}")

          File.mkdir_p!(tmp_dir)
          on_exit(fn -> File.rm_rf(tmp_dir) end)

          timeout_pids_file = Path.join(tmp_dir, "timeout.pids")
          fake_sh = Path.join(tmp_dir, "sh")
          fake_sudo = Path.join(tmp_dir, "sudo")
          fake_timeout = Path.join(tmp_dir, "timeout")

          File.write!(fake_sh, "#!/bin/sh\nexec #{Shell.quote_arg(dash_path)} \"$@\"\n")

          File.write!(fake_sudo, """
          #!/bin/sh
          if [ "$1" = "-n" ]; then
            shift
            [ "$1" = "true" ] && exit 0
            exec "$@"
          fi
          exit 1
          """)

          File.write!(fake_timeout, """
          #!/bin/sh
          _secs="$1"
          shift
          echo $$ >> #{Shell.quote_arg(timeout_pids_file)}
          exec 5<&0
          "$@" <&5 &
          _child=$!
          exec 5<&-
          (sleep "$_secs" && kill "$_child" 2>/dev/null) >/dev/null 2>&1 &
          _timer=$!
          trap 'kill "$_child" "$_timer" 2>/dev/null; wait "$_child" "$_timer" 2>/dev/null; exit 143' TERM INT HUP
          wait "$_child"
          _rc=$?
          kill "$_timer" 2>/dev/null
          wait "$_timer" 2>/dev/null
          exit "$_rc"
          """)

          Enum.each([fake_sh, fake_sudo, fake_timeout], &File.chmod!(&1, 0o755))

          env = [{~c"PATH", String.to_charlist("#{tmp_dir}:#{System.get_env("PATH")}")}]

          cmd =
            "i=0; while [ ! -s #{Shell.quote_arg(timeout_pids_file)} ] && [ \"$i\" -lt 40 ]; do sleep 0.05; i=$((i+1)); done; printf 'done'"

          wrapped = Shell.wrap_supervised_sudo(cmd, nil, 60)

          port =
            Port.open({:spawn_executable, dash_path}, [
              :binary,
              :exit_status,
              :stderr_to_stdout,
              env: env,
              args: ["-c", wrapped]
            ])

          timeout_pids =
            timeout_pids_file
            |> wait_for_file(1_000)
            |> String.split("\n", trim: true)
            |> Enum.map(&String.to_integer/1)

          assert timeout_pids != []

          {out, status} = collect_port_output(port, "", 3_000)
          assert status == 0
          assert out == "done"

          # Verify the timeout branch actually ran and left no orphaned watchdog process.
          Enum.each(timeout_pids, fn pid -> assert wait_until_dead(pid, 2_000) end)

          # Also verify long-running child terminates promptly on stdin close under dash + timeout.
          pid_file = Path.join(tmp_dir, "child.pid")

          long_wrapped =
            Shell.wrap_supervised_sudo(
              "echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30",
              nil,
              60
            )

          assert_killed_on_stdin_close(dash_path, long_wrapped, pid_file, env)
      end
    end

    test "wrap_supervised_sudo password mode terminates child via unlinked FIFO on stdin close" do
      tmp_dir = Path.join(System.tmp_dir!(), "caudata-sudo-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      fake_sudo = Path.join(tmp_dir, "sudo")
      pw_file = Path.join(tmp_dir, "pw")
      pid_file = Path.join(tmp_dir, "child.pid")
      sentinel_dir = Path.join(tmp_dir, "tmp")
      File.mkdir_p!(sentinel_dir)

      File.write!(fake_sudo, """
      #!/bin/sh
      if [ "$1" = "-S" ]; then
        shift
        if [ "$1" = "-p" ]; then
          shift
          shift
        fi
        IFS= read -r _pw
        printf '%s' "$_pw" > #{Shell.quote_arg(pw_file)}
        exec "$@"
      fi
      exit 1
      """)

      File.chmod!(fake_sudo, 0o755)

      cmd = "echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30"
      password = "s3cr3t'pw$with\"chars"
      wrapped = Shell.wrap_supervised_sudo(cmd, password)
      path_env = "#{tmp_dir}:#{System.get_env("PATH")}"

      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          env: [
            {~c"PATH", String.to_charlist(path_env)},
            {~c"TMPDIR", String.to_charlist(sentinel_dir)}
          ],
          args: ["-c", wrapped]
        ])

      child_pid = wait_for_pid_file(pid_file)
      assert wait_for_file(pw_file) == password
      assert process_alive?(child_pid)
      assert File.ls!(sentinel_dir) == []

      Port.close(port)

      assert wait_until_dead(child_pid, 2_000)
      assert File.ls!(sentinel_dir) == []
    end

    test "wrap_supervised_sudo password mode cleans up feeder when child exits normally" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "caudata-sudo-exit-#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      fake_sudo = Path.join(tmp_dir, "sudo")

      File.write!(fake_sudo, """
      #!/bin/sh
      if [ "$1" = "-S" ]; then
        shift
        if [ "$1" = "-p" ]; then
          shift
          shift
        fi
        IFS= read -r _pw
        exec "$@"
      fi
      exit 1
      """)

      File.chmod!(fake_sudo, 0o755)

      wrapped = Shell.wrap_supervised_sudo("printf 'done'", "pw")
      path_env = "#{tmp_dir}:#{System.get_env("PATH")}"

      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          env: [{~c"PATH", String.to_charlist(path_env)}],
          args: ["-c", wrapped]
        ])

      {out, status} = collect_port_output(port, "", 3_000)
      assert status == 0
      assert out == "done"
    end

    test "wrap_supervised escalates SIGTERM to SIGKILL when child ignores TERM" do
      pid_file =
        Path.join(System.tmp_dir!(), "caudata-ignore-term-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm(pid_file) end)

      cmd = "trap '' TERM; echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30"
      wrapped = Shell.wrap_supervised(cmd)

      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: ["-c", wrapped]
        ])

      {:os_pid, sh_pid} = Port.info(port, :os_pid)
      child_pid = wait_for_pid_file(pid_file)
      assert process_alive?(child_pid)

      {_, 0} = System.cmd("kill", ["-TERM", Integer.to_string(sh_pid)], stderr_to_stdout: true)
      assert wait_until_dead(child_pid, 3_000)
      safe_close_port(port)
    end

    test "wrap_supervised_sudo password mode removes temp dir when mkfifo fails" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "caudata-mkfifo-#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      fake_sudo = Path.join(tmp_dir, "sudo")
      fake_mkfifo = Path.join(tmp_dir, "mkfifo")
      sentinel_dir = Path.join(tmp_dir, "tmp")
      File.mkdir_p!(sentinel_dir)

      File.write!(fake_sudo, """
      #!/bin/sh
      if [ "$1" = "-S" ]; then
        shift
        if [ "$1" = "-p" ]; then
          shift
          shift
        fi
        IFS= read -r _pw
        exec "$@"
      fi
      exit 1
      """)

      File.write!(fake_mkfifo, "#!/bin/sh\nexit 1\n")
      File.chmod!(fake_sudo, 0o755)
      File.chmod!(fake_mkfifo, 0o755)

      wrapped = Shell.wrap_supervised_sudo("printf 'fallback'", "pw")
      path_env = "#{tmp_dir}:#{System.get_env("PATH")}"

      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          env: [
            {~c"PATH", String.to_charlist(path_env)},
            {~c"TMPDIR", String.to_charlist(sentinel_dir)}
          ],
          args: ["-c", wrapped]
        ])

      {out, status} = collect_port_output(port, "", 3_000)
      assert status == 0
      assert out == "fallback"
      assert File.ls!(sentinel_dir) == []
    end

    test "wrap_supervised_sudo skips FIFO/feeder when sudo -n works even if password is set" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "caudata-nopass-#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      fake_sudo = Path.join(tmp_dir, "sudo")
      fake_mkfifo = Path.join(tmp_dir, "mkfifo")
      marker = Path.join(tmp_dir, "mkfifo_called")
      pid_file = Path.join(tmp_dir, "child.pid")

      File.write!(fake_sudo, """
      #!/bin/sh
      if [ "$1" = "-n" ]; then
        shift
        if [ "$1" = "true" ]; then
          exit 0
        fi
        exec "$@"
      fi
      exit 99
      """)

      File.write!(fake_mkfifo, "#!/bin/sh\necho called > #{Shell.quote_arg(marker)}\nexit 1\n")
      File.chmod!(fake_sudo, 0o755)
      File.chmod!(fake_mkfifo, 0o755)

      cmd = "echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30"
      wrapped = Shell.wrap_supervised_sudo(cmd, "unused-pw")
      path_env = "#{tmp_dir}:#{System.get_env("PATH")}"

      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          env: [{~c"PATH", String.to_charlist(path_env)}],
          args: ["-c", wrapped]
        ])

      child_pid = wait_for_pid_file(pid_file)
      assert process_alive?(child_pid)
      refute File.exists?(marker)

      Port.close(port)
      assert wait_until_dead(child_pid, 2_000)
    end

    test "wrap_supervised kills silent child on half-open pipe (no EOF) after heartbeat timeout" do
      pid_file =
        Path.join(System.tmp_dir!(), "caudata-halfopen-#{System.unique_integer([:positive])}.pid")

      on_exit(fn -> File.rm(pid_file) end)

      cmd = "echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30"
      wrapped = Shell.wrap_supervised(cmd, 1)

      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: ["-c", wrapped]
        ])

      child_pid = wait_for_pid_file(pid_file)
      assert process_alive?(child_pid)

      # Keep port/stdin open with NO EOF and NO heartbeat (simulates Mac lid close / half-open TCP).
      assert wait_until_dead(child_pid, 3_500)
      safe_close_port(port)
    end

    test "wrap_supervised stays alive while heartbeats arrive, then dies when they stop" do
      pid_file =
        Path.join(System.tmp_dir!(), "caudata-hb-#{System.unique_integer([:positive])}.pid")

      on_exit(fn -> File.rm(pid_file) end)

      cmd = "echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30"
      wrapped = Shell.wrap_supervised(cmd, 1)

      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: ["-c", wrapped]
        ])

      child_pid = wait_for_pid_file(pid_file)
      assert process_alive?(child_pid)

      # Send heartbeats every 350ms for 1.75s (> 1s timeout) — child must stay alive.
      for _ <- 1..5 do
        Port.command(port, "\n")
        Process.sleep(350)
        assert process_alive?(child_pid)
      end

      # Stop sending heartbeats while keeping port open — child must die.
      assert wait_until_dead(child_pid, 3_500)
      safe_close_port(port)
    end

    test "wrap_supervised_sudo password mode forwards heartbeats through FIFO and times out on silence" do
      tmp_dir = Path.join(System.tmp_dir!(), "caudata-swhb-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      fake_sudo = Path.join(tmp_dir, "sudo")
      pid_file = Path.join(tmp_dir, "child.pid")

      File.write!(fake_sudo, """
      #!/bin/sh
      if [ "$1" = "-S" ]; then
        shift
        if [ "$1" = "-p" ]; then
          shift
          shift
        fi
        IFS= read -r _pw
        exec "$@"
      fi
      exit 1
      """)

      File.chmod!(fake_sudo, 0o755)

      cmd = "echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30"
      wrapped = Shell.wrap_supervised_sudo(cmd, "secret", 1)
      path_env = "#{tmp_dir}:#{System.get_env("PATH")}"

      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          env: [{~c"PATH", String.to_charlist(path_env)}],
          args: ["-c", wrapped]
        ])

      child_pid = wait_for_pid_file(pid_file)
      assert process_alive?(child_pid)

      for _ <- 1..5 do
        Port.command(port, "\n")
        Process.sleep(350)
        assert process_alive?(child_pid)
      end

      # Simulate half-open drop (stop heartbeats, keep port open).
      assert wait_until_dead(child_pid, 3_500)
      safe_close_port(port)
    end

    test "wrap_supervised_sudo falls back to unprivileged sh with watchdog when sudo rejects password" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "caudata-sudo-reject-#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      fake_sudo = Path.join(tmp_dir, "sudo")
      pid_file = Path.join(tmp_dir, "child.pid")
      File.write!(fake_sudo, "#!/bin/sh\nexit 1\n")
      File.chmod!(fake_sudo, 0o755)

      env = [{~c"PATH", String.to_charlist("#{tmp_dir}:#{System.get_env("PATH")}")}]

      # Short command succeeds via fallback sh -c
      wrapped_short = Shell.wrap_supervised_sudo("printf 'unpriv-ok'", "wrong-sudo-pw")

      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          env: env,
          args: ["-c", wrapped_short]
        ])

      assert {"unpriv-ok", 0} = collect_port_output(port, "", 3_000)

      # Long-running command retains stdin-EOF watchdog in fallback mode
      wrapped_long =
        Shell.wrap_supervised_sudo("echo $$ > #{Shell.quote_arg(pid_file)}; sleep 30", "wrong-pw")

      assert_killed_on_stdin_close(System.find_executable("sh"), wrapped_long, pid_file, env)
    end
  end

  defp fake_nopass_sudo_env do
    tmp_dir =
      Path.join(System.tmp_dir!(), "caudata-nopass-sudo-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    fake_sudo = Path.join(tmp_dir, "sudo")

    File.write!(fake_sudo, """
    #!/bin/sh
    if [ "$1" = "-n" ]; then
      shift
      if [ "$1" = "true" ]; then
        exit 0
      fi
      exec "$@"
    fi
    exit 1
    """)

    File.chmod!(fake_sudo, 0o755)
    [{~c"PATH", String.to_charlist("#{tmp_dir}:#{System.get_env("PATH")}")}]
  end

  defp assert_killed_on_stdin_close(shell_path, wrapped, pid_file, env \\ nil) do
    opts = [:binary, :exit_status, :stderr_to_stdout, args: ["-c", wrapped]]
    opts = if env, do: [{:env, env} | opts], else: opts
    port = Port.open({:spawn_executable, shell_path}, opts)

    child_pid = wait_for_pid_file(pid_file)
    assert process_alive?(child_pid)

    Port.close(port)
    assert wait_until_dead(child_pid, 2_000)
  end

  defp wait_for_pid_file(path, timeout_ms \\ 2_000) do
    path
    |> wait_for_file(timeout_ms)
    |> String.trim()
    |> String.to_integer()
  end

  defp wait_for_file(path, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_file(path, deadline)
  end

  defp do_wait_for_file(path, deadline) do
    case File.read(path) do
      {:ok, content} ->
        if String.trim(content) != "" do
          content
        else
          retry_wait_for_file(path, deadline)
        end

      _ ->
        retry_wait_for_file(path, deadline)
    end
  end

  defp retry_wait_for_file(path, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      Process.sleep(20)
      do_wait_for_file(path, deadline)
    else
      flunk("Timed out waiting for #{path}")
    end
  end

  defp process_alive?(pid) do
    {_out, status} = System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true)
    status == 0
  end

  defp wait_until_dead(pid, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until_dead(pid, deadline)
  end

  defp do_wait_until_dead(pid, deadline) do
    if process_alive?(pid) do
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(25)
        do_wait_until_dead(pid, deadline)
      else
        System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true)
        false
      end
    else
      true
    end
  end

  defp safe_close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp collect_port_output(port, acc, timeout_ms) do
    receive do
      {^port, {:data, chunk}} ->
        collect_port_output(port, acc <> chunk, timeout_ms)

      {^port, {:exit_status, status}} ->
        {acc, status}
    after
      timeout_ms ->
        Port.close(port)
        flunk("Timed out waiting for port exit; output so far: #{inspect(acc)}")
    end
  end
end
