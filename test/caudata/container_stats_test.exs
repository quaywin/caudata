defmodule Caudata.ContainerStatsTest do
  use ExUnit.Case, async: true

  alias Caudata.ContainerStats

  describe "parse_hdr_line/1" do
    test "parses host memtotal and cpu count" do
      assert ContainerStats.parse_hdr_line("CTM_HDR: 8388608 4") == {8_388_608, 4}
    end

    test "rejects malformed lines" do
      assert ContainerStats.parse_hdr_line("CTM_HDR: abc 4") == nil
      assert ContainerStats.parse_hdr_line("CTM_HDR: 100") == nil
      assert ContainerStats.parse_hdr_line("CTM: 1 2 3") == nil
      assert ContainerStats.parse_hdr_line("CTM_HDR: 100 0") == nil
    end
  end

  describe "parse_ctm_line/1" do
    test "parses raw counters" do
      line = "CTM: abc123 42 12345 104857600 10485760 1000000 536870912 1000 2000"

      assert ContainerStats.parse_ctm_line(line) == %{
               id: "abc123",
               ts_ms: 12_345,
               mem_bytes: 104_857_600,
               file_bytes: 10_485_760,
               cpu_usec: 1_000_000,
               mem_max_bytes: 536_870_912,
               rx_bytes: 1000,
               tx_bytes: 2000
             }
    end

    test "rejects malformed lines" do
      assert ContainerStats.parse_ctm_line("CTM: abc 42 1000 notanumber 0 0 0 0 0") == nil
      assert ContainerStats.parse_ctm_line("CTM: abc 42 1000") == nil
      assert ContainerStats.parse_ctm_line("garbage") == nil
    end

    test "normalizes cgroup v1 unlimited limit (2^64-1) to 0" do
      line = "CTM: abc 42 1000 104857600 0 0 18446744073709551615 0 0"
      parsed = ContainerStats.parse_ctm_line(line)
      assert parsed.mem_max_bytes == 0
    end

    test "keeps real limits below the unlimited threshold" do
      line = "CTM: abc 42 1000 104857600 0 0 536870912 0 0"
      parsed = ContainerStats.parse_ctm_line(line)
      assert parsed.mem_max_bytes == 536_870_912
    end
  end

  describe "working_set/2" do
    test "subtracts cache from cgroup usage (docker stats semantics)" do
      assert ContainerStats.working_set(104_857_600, 10_485_760) == 94_371_840
    end

    test "clamps at zero when cache exceeds usage" do
      assert ContainerStats.working_set(100, 200) == 0
    end
  end

  describe "cpu_percent/4" do
    test "computes multi-core percent like docker stats" do
      # 3s CPU over 3s wall = 1 full core = 100%, regardless of host core count
      assert ContainerStats.cpu_percent(1_000_000, 4_000_000, 3000, 4) == 100.0
      # 12s CPU over 3s wall on 4 cores = 400%
      assert ContainerStats.cpu_percent(1_000_000, 13_000_000, 3000, 4) == 400.0
    end

    test "single core usage" do
      # 0.5s CPU over 1s wall on 1 core = 50%
      assert ContainerStats.cpu_percent(0, 500_000, 1000, 1) == 50.0
    end

    test "clamps negative deltas to zero" do
      assert ContainerStats.cpu_percent(5_000_000, 1_000_000, 1000, 2) == 0.0
    end

    test "caps at ncpu * 100" do
      assert ContainerStats.cpu_percent(0, 10_000_000, 1000, 2) == 200.0
    end
  end

  describe "format_bytes/1" do
    test "docker-stats style units" do
      assert ContainerStats.format_bytes(0) == "0B"
      assert ContainerStats.format_bytes(512) == "512B"
      assert ContainerStats.format_bytes(1024) == "1KiB"
      assert ContainerStats.format_bytes(943_718) == "921.6KiB"
      assert ContainerStats.format_bytes(1_048_576) == "1MiB"
      assert ContainerStats.format_bytes(47_185_920) == "45MiB"
      assert ContainerStats.format_bytes(1_073_741_824) == "1GiB"
      assert ContainerStats.format_bytes(2_085_067_161) == "1.94GiB"
      assert ContainerStats.format_bytes(nil) == "--"
    end
  end

  describe "format_mem_pair/2" do
    test "pairs used with limit" do
      assert ContainerStats.format_mem_pair(94_371_840, 1_073_741_824) == "90MiB / 1GiB"
    end

    test "zero limit falls back to used only" do
      assert ContainerStats.format_mem_pair(94_371_840, 0) == "90MiB"
      assert ContainerStats.format_mem_pair(nil, nil) == "--"
    end
  end

  describe "format_cpu/1" do
    test "renders percent with two decimals" do
      assert ContainerStats.format_cpu(400.0) == "400.00%"
      assert ContainerStats.format_cpu(0.0) == "0.00%"
      assert ContainerStats.format_cpu(nil) == "--"
    end
  end

  describe "batch_script/0" do
    test "reads cgroups directly and preserves docker-stats and cache invariants" do
      script = ContainerStats.batch_script()

      assert script =~ "caudata-batch-stats"
      assert script =~ "command -v docker"
      assert script =~ "[ -d /sys/fs/cgroup ]"
      assert script =~ "docker ps -q --no-trunc"
      assert script =~ "printf '%s %s %s\\n'"
      assert script =~ "memory.current"
      assert script =~ ~s($1 == "inactive_file")
      assert script =~ ~s($1 == "total_inactive_file")
      assert script =~ "cpu.stat"
      assert script =~ "memory.usage_in_bytes"
      assert script =~ "$2 ~ /(^|,)cpuacct(,|$)/"
      assert script =~ "$1 / 1000"
      assert script =~ "%.0f"
      assert script =~ "HostConfig.NetworkMode"
      assert script =~ "/ns/net"
      assert script =~ "PIPE"
      assert script =~ ~s(trap 'rm -f "$cache"; exit 0' HUP INT TERM PIPE)
      assert script =~ ~s{case "$cpid" in ""|0|*[!0-9]*) continue ;; esac}
      refute script =~ "exit 141"
      refute script =~ ~s($1 == "file")
      refute script =~ "docker stats"

      {hdr_pos, _} = :binary.match(script, ~s(echo "CTM_HDR:))
      {for_pos, _} = :binary.match(script, "for cid in")
      assert hdr_pos < for_pos
    end

    test "includes sanitized systemd and launchd enabled services and parses CTM lines" do
      script =
        ContainerStats.batch_script([
          "systemd:nginx.service",
          "postgres.service",
          "launchd:com.example.worker",
          "homebrew.mxcl.redis",
          "bad;rm -rf /",
          "systemd:bad$(id).service"
        ])

      assert script =~ "systemd_units='nginx.service postgres.service'"
      assert script =~ "launchd_labels='com.example.worker homebrew.mxcl.redis'"
      refute script =~ "rm -rf"
      refute script =~ "$(id)"
      assert script =~ "systemctl show --property=Id,ActiveState,ControlGroup,MemoryCurrent,MemoryMax,CPUUsageNSec"
      assert script =~ "CTM: systemd:$suid"
      assert script =~ "launchctl list"
      assert script =~ "ps -o pid=,rss=,cputime="
      assert script =~ "CTM: launchd:$llabel"

      assert ContainerStats.parse_ctm_line("CTM: systemd:nginx.service 0 1000 52428800 1048576 250000 0 0 0") == %{
               id: "systemd:nginx.service",
               ts_ms: 1000,
               mem_bytes: 52_428_800,
               file_bytes: 1_048_576,
               cpu_usec: 250_000,
               mem_max_bytes: 0,
               rx_bytes: 0,
               tx_bytes: 0
             }

      assert ContainerStats.parse_ctm_line("CTM: launchd:com.example.worker 555 2000 31457280 0 1200000 0 0 0") == %{
               id: "launchd:com.example.worker",
               ts_ms: 2000,
               mem_bytes: 31_457_280,
               file_bytes: 0,
               cpu_usec: 1_200_000,
               mem_max_bytes: 0,
               rx_bytes: 0,
               tx_bytes: 0
             }
    end

    test "batch_script/1 has valid POSIX sh syntax and emits CTM lines for systemd and launchd" do
      bin_dir = Path.join(System.tmp_dir!(), "caudata_ctm_test_#{System.unique_integer([:positive])}")
      File.mkdir_p!(bin_dir)
      on_exit(fn -> File.rm_rf!(bin_dir) end)

      write_exec = fn name, body ->
        path = Path.join(bin_dir, name)
        File.write!(path, "#!/bin/sh\n" <> body <> "\n")
        File.chmod!(path, 0o755)
      end

      write_exec.("systemctl", """
      cat <<'EOF'
      Id=nginx.service
      ActiveState=active
      ControlGroup=
      MemoryCurrent=52428800
      MemoryMax=104857600
      CPUUsageNSec=250000000

      Id=stopped.service
      ActiveState=inactive
      ControlGroup=
      MemoryCurrent=[not set]
      MemoryMax=infinity
      CPUUsageNSec=0
      EOF
      """)

      write_exec.("launchctl", """
      printf 'PID\\tStatus\\tLabel\\n'
      printf '555\\t0\\tcom.example.worker\\n'
      printf '-\\t0\\tcom.example.idle\\n'
      """)

      write_exec.("ps", """
      printf '  555 30720   1:02.50\\n'
      """)

      script =
        ContainerStats.batch_script([
          "systemd:nginx.service",
          "systemd:stopped.service",
          "launchd:com.example.worker",
          "launchd:com.example.idle"
        ])

      one_shot = String.replace(script, "\n  sleep 2\n", "\n  break\n")
      assert {_, 0} = System.cmd("sh", ["-n", "-c", script])

      {output, 0} =
        System.cmd("sh", ["-c", one_shot],
          env: [{"PATH", bin_dir <> ":" <> (System.get_env("PATH") || "/usr/bin:/bin")}]
        )

      lines = String.split(output, "\n", trim: true)
      assert Enum.any?(lines, &match?({_, _}, ContainerStats.parse_hdr_line(&1)))

      parsed =
        lines
        |> Enum.map(&ContainerStats.parse_ctm_line/1)
        |> Enum.reject(&is_nil/1)
        |> Map.new(&{&1.id, &1})

      assert %{mem_bytes: 52_428_800, file_bytes: 0, cpu_usec: 250_000, mem_max_bytes: 104_857_600} =
               parsed["systemd:nginx.service"]

      assert %{mem_bytes: 31_457_280, file_bytes: 0, cpu_usec: 62_500_000, mem_max_bytes: 0} =
               parsed["launchd:com.example.worker"]

      refute Map.has_key?(parsed, "systemd:stopped.service")
      refute Map.has_key?(parsed, "launchd:com.example.idle")
    end
  end
end
