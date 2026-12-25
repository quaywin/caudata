defmodule Caudata.ContainerStats do
  @moduledoc """
  Pure helpers for the batch container stats collector.

  Instead of streaming `docker stats` per container (one Docker daemon stats
  stream per container), a single SSH channel runs {@link batch_script/0} which
  reads cgroup memory/CPU counters directly for every running container and
  emits raw counter lines:

      CTM_HDR: <memtotal_kb> <ncpu>
      CTM: <id> <cpid> <ts_ms> <mem_bytes> <file_bytes> <cpu_usec> <memmax_bytes> <rx> <tx>

  The client-side worker derives the same numbers `docker stats` reports
  (working set memory, CPU percent of all host cores, network rates) from the
  deltas between consecutive samples, so the remote loop stays stateless.
  """

  # Memory limits at or above this (1 EiB) are treated as unlimited: cgroup v1
  # reports `memory.limit_in_bytes` as 2^64-1 when no limit is set.
  @unlimited_threshold 1_152_921_504_606_846_976

  # Safe characters for systemd unit names and launchd labels interpolated into shell.
  @safe_service_name ~r/^[A-Za-z0-9_.@:-]+$/

  @doc """
  Remote POSIX `sh` script for the batch stats collector.

  Reads cgroup memory/CPU counters directly for every running Docker container,
  and optionally collects live RAM/CPU for enabled `systemd` units (Linux) and
  `launchd` labels (macOS) on the same SSH channel.

  Steady-state cost per cycle for Docker is pure file reads: one `docker ps -q --no-trunc`
  plus per-container reads of `/proc/<pid>/cgroup`, `memory.current`, `memory.stat`,
  `cpu.stat` and `/proc/<pid>/net/dev`. `docker inspect` only runs the first time a
  container id is seen (and again whenever its cached pid disappears).
  """
  @spec batch_script([String.t()]) :: String.t()
  def batch_script(enabled_services \\ []) do
    {systemd_units, launchd_labels} = partition_services(enabled_services)
    systemd_units_str = Enum.join(systemd_units, " ")
    launchd_labels_str = Enum.join(launchd_labels, " ")

    """
    # caudata-batch-stats
    systemd_units='#{systemd_units_str}'
    launchd_labels='#{launchd_labels_str}'
    has_docker=0
    has_systemd=0
    has_launchd=0
    command -v docker >/dev/null 2>&1 && [ -d /sys/fs/cgroup ] && has_docker=1
    command -v systemctl >/dev/null 2>&1 && [ -n "$systemd_units" ] && has_systemd=1
    command -v launchctl >/dev/null 2>&1 && [ -n "$launchd_labels" ] && has_launchd=1
    [ "$has_docker" = "0" ] && [ "$has_systemd" = "0" ] && [ "$has_launchd" = "0" ] && exit 0
    cache="/tmp/.caudata-ctm-$$"
    : > "$cache"
    trap 'rm -f "$cache"' EXIT
    trap 'rm -f "$cache"; exit 0' HUP INT TERM PIPE
    ncpu=$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
    case "$ncpu" in ""|*[!0-9]*) ncpu=1 ;; esac
    memtotal=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    if [ -z "$memtotal" ] && command -v sysctl >/dev/null 2>&1; then
      memtotal=$(sysctl -n hw.memsize 2>/dev/null | awk '{printf "%.0f", $1 / 1024}')
    fi
    case "$memtotal" in ""|*[!0-9]*) memtotal=0 ;; esac
    h_ns=$(readlink /proc/1/ns/net 2>/dev/null || readlink /proc/$$/ns/net 2>/dev/null)

    while true; do
      echo "CTM_HDR: $memtotal $ncpu"
      if [ -r /proc/uptime ]; then
        ts=$(awk '{printf "%.0f", $1 * 1000}' /proc/uptime 2>/dev/null)
      else
        ts=$(date +%s 2>/dev/null | awk '{printf "%.0f", $1 * 1000}')
      fi
      case "$ts" in ""|*[!0-9]*) ts=0 ;; esac
      if [ "$has_docker" = "1" ]; then
        resolved=""
        for cid in $(docker ps -q --no-trunc); do
          set -- $(awk -v id="$cid" '$1 == id {print $2, $3; exit}' "$cache" 2>/dev/null)
          cpid=$1
          hnet=$2
          if [ -z "$cpid" ] || [ ! -d "/proc/$cpid" ]; then
            set -- $(docker inspect -f '{{.State.Pid}} {{.HostConfig.NetworkMode}}' "$cid" 2>/dev/null)
            cpid=$1
            if [ "$2" = "host" ]; then hnet=1; else hnet=0; fi
          fi
          case "$hnet" in 1) ;; *) hnet=0 ;; esac
          case "$cpid" in ""|0|*[!0-9]*) continue ;; esac
          resolved="$resolved $cid $cpid $hnet"

          cg2=$(awk -F: '$1 == "0" {print $3; exit}' "/proc/$cpid/cgroup" 2>/dev/null)
          mem=""; file=""; cpu=""; memmax=""
          if [ -n "$cg2" ] && [ -r "/sys/fs/cgroup$cg2/memory.current" ]; then
            mem=$(cat "/sys/fs/cgroup$cg2/memory.current" 2>/dev/null)
            file=$(awk '$1 == "inactive_file" {print $2; exit}' "/sys/fs/cgroup$cg2/memory.stat" 2>/dev/null)
            cpu=$(awk '$1 == "usage_usec" {print $2; exit}' "/sys/fs/cgroup$cg2/cpu.stat" 2>/dev/null)
            memmax=$(cat "/sys/fs/cgroup$cg2/memory.max" 2>/dev/null)
          fi
          if [ -z "$mem" ]; then
            cm=$(awk -F: '$2 ~ /(^|,)memory(,|$)/ {print $3; exit}' "/proc/$cpid/cgroup" 2>/dev/null)
            if [ -n "$cm" ] && [ -r "/sys/fs/cgroup/memory$cm/memory.usage_in_bytes" ]; then
              mem=$(cat "/sys/fs/cgroup/memory$cm/memory.usage_in_bytes" 2>/dev/null)
              file=$(awk '$1 == "total_inactive_file" {t=$2} $1 == "inactive_file" {i=$2} END {print (t != "" ? t : i+0)}' "/sys/fs/cgroup/memory$cm/memory.stat" 2>/dev/null)
              memmax=$(cat "/sys/fs/cgroup/memory$cm/memory.limit_in_bytes" 2>/dev/null)
            fi
          fi
          if [ -z "$cpu" ]; then
            cc=$(awk -F: '$2 ~ /(^|,)cpuacct(,|$)/ {print $3; exit}' "/proc/$cpid/cgroup" 2>/dev/null)
            [ -n "$cc" ] || cc="$cg2"
            if [ -n "$cc" ] && [ -r "/sys/fs/cgroup/cpuacct$cc/cpuacct.usage" ]; then
              cpu=$(awk '{printf "%.0f", $1 / 1000}' "/sys/fs/cgroup/cpuacct$cc/cpuacct.usage" 2>/dev/null)
            fi
          fi
          case "$memmax" in ""|"max") memmax=0 ;; esac
          case "$mem" in ""|*[!0-9]*) mem=0 ;; esac
          case "$file" in ""|*[!0-9]*) file=0 ;; esac
          case "$cpu" in ""|*[!0-9]*) cpu=0 ;; esac
          case "$memmax" in *[!0-9]*) memmax=0 ;; esac

          rx=0; tx=0
          if [ "$hnet" != "1" ] && [ -r "/proc/$cpid/net/dev" ]; then
            c_ns=$(readlink "/proc/$cpid/ns/net" 2>/dev/null)
            if [ -z "$c_ns" ] || [ -z "$h_ns" ] || [ "$c_ns" != "$h_ns" ]; then
              set -- $(awk '/:/ && $1 !~ /^(lo|docker|veth|br-)/ { sub(/.*:/, ""); rx += $1; tx += $9 } END { printf "%d %d", rx, tx }' "/proc/$cpid/net/dev" 2>/dev/null)
              rx=${1:-0}
              tx=${2:-0}
            fi
          fi

          echo "CTM: $cid $cpid $ts $mem $file $cpu $memmax $rx $tx"
        done
        if [ -n "$resolved" ]; then
          printf '%s %s %s\\n' $resolved > "$cache" 2>/dev/null
        else
          : > "$cache"
        fi
      fi

      if [ "$has_systemd" = "1" ]; then
        systemctl show --property=Id,ActiveState,ControlGroup,MemoryCurrent,MemoryMax,CPUUsageNSec --no-pager $systemd_units 2>/dev/null | awk -F= '
          function emit() {
            if (id != "" && act == "active") {
              print id, (cg != "" ? cg : "-"), (mc ~ /^[0-9]+$/ ? mc : "0"), (mm ~ /^[0-9]+$/ ? mm : "0"), (cn ~ /^[0-9]+$/ ? cn : "0")
            }
            id=""; act=""; cg=""; mc=""; mm=""; cn=""
          }
          /^$/ { emit(); next }
          $1 == "Id" { id = substr($0, 4) }
          $1 == "ActiveState" { act = substr($0, 13) }
          $1 == "ControlGroup" { cg = substr($0, 14) }
          $1 == "MemoryCurrent" { mc = substr($0, 15) }
          $1 == "MemoryMax" { mm = substr($0, 11) }
          $1 == "CPUUsageNSec" { cn = substr($0, 14) }
          END { emit() }
        ' | while read -r suid scg smem smax scpu; do
          [ -n "$suid" ] || continue
          sfile=0
          scpu_u=0
          if [ "$scg" != "-" ] && [ -r "/sys/fs/cgroup$scg/memory.current" ]; then
            smem=$(cat "/sys/fs/cgroup$scg/memory.current" 2>/dev/null)
            sfile=$(awk '$1 == "inactive_file" {print $2; exit}' "/sys/fs/cgroup$scg/memory.stat" 2>/dev/null)
            scpu_u=$(awk '$1 == "usage_usec" {print $2; exit}' "/sys/fs/cgroup$scg/cpu.stat" 2>/dev/null)
          else
            case "$scpu" in ""|*[!0-9]*) scpu_u=0 ;; *) scpu_u=$((scpu / 1000)) ;; esac
          fi
          case "$smem" in ""|*[!0-9]*) smem=0 ;; esac
          case "$sfile" in ""|*[!0-9]*) sfile=0 ;; esac
          case "$scpu_u" in ""|*[!0-9]*) scpu_u=0 ;; esac
          case "$smax" in ""|*[!0-9]*) smax=0 ;; esac
          if [ "$smem" -gt 0 ] 2>/dev/null; then
            echo "CTM: systemd:$suid 0 $ts $smem $sfile $scpu_u $smax 0 0"
          fi
        done
      fi

      if [ "$has_launchd" = "1" ]; then
        lmap=$(launchctl list 2>/dev/null | awk -v want="$launchd_labels" '
          BEGIN { n = split(want, arr, " "); for (i = 1; i <= n; i++) targets[arr[i]] = 1 }
          $1 ~ /^[0-9]+$/ && $1 > 0 && ($3 in targets) { printf "%s%s=%s", (c++ ? " " : ""), $1, $3 }
        ')
        if [ -n "$lmap" ]; then
          lpids=$(printf '%s\\n' "$lmap" | awk '{for (i = 1; i <= NF; i++) { sub(/=.*/, "", $i); printf "%s%s", (i > 1 ? "," : ""), $i }}')
          ps -o pid=,rss=,cputime= -p "$lpids" 2>/dev/null | awk -v map="$lmap" '
            BEGIN {
              n = split(map, pairs, " ")
              for (i = 1; i <= n; i++) {
                eq = index(pairs[i], "=")
                if (eq > 0) pid_label[substr(pairs[i], 1, eq - 1)] = substr(pairs[i], eq + 1)
              }
            }
            function parse_cpu_us(t,   days, dparts, rest, hms, n2, sec) {
              days = 0; rest = t
              if (index(rest, "-") > 0) {
                split(rest, dparts, "-")
                days = dparts[1] + 0
                rest = dparts[2]
              }
              n2 = split(rest, hms, ":")
              if (n2 == 3) sec = days * 86400 + hms[1] * 3600 + hms[2] * 60 + hms[3]
              else if (n2 == 2) sec = days * 86400 + hms[1] * 60 + hms[2]
              else sec = rest + 0
              return sec * 1000000
            }
            $1 in pid_label {
              mem = ($2 + 0) * 1024
              if (mem > 0) {
                printf "%s %s %.0f %.0f\\n", pid_label[$1], $1, mem, parse_cpu_us($3)
              }
            }
          ' | while read -r llabel lpid lmem lcpu; do
            [ -n "$llabel" ] || continue
            echo "CTM: launchd:$llabel $lpid $ts $lmem 0 $lcpu 0 0 0"
          done
        fi
      fi
      sleep 2
    done
    """
  end

  defp partition_services(enabled_services) when is_list(enabled_services) do
    enabled_services
    |> Enum.map(&(&1 |> to_string() |> String.trim()))
    |> Enum.filter(&(&1 != ""))
    |> Enum.reduce({[], []}, fn entry, {sys_acc, lch_acc} ->
      cond do
        String.starts_with?(entry, "systemd:") ->
          unit = String.replace_prefix(entry, "systemd:", "")

          if Regex.match?(@safe_service_name, unit),
            do: {[unit | sys_acc], lch_acc},
            else: {sys_acc, lch_acc}

        String.starts_with?(entry, "launchd:") ->
          label = String.replace_prefix(entry, "launchd:", "")

          if Regex.match?(@safe_service_name, label),
            do: {sys_acc, [label | lch_acc]},
            else: {sys_acc, lch_acc}

        not Regex.match?(@safe_service_name, entry) ->
          {sys_acc, lch_acc}

        String.ends_with?(entry, ".service") ->
          {[entry | sys_acc], lch_acc}

        true ->
          {sys_acc, [entry | lch_acc]}
      end
    end)
    |> then(fn {sys, lch} ->
      {sys |> Enum.uniq() |> Enum.sort(), lch |> Enum.uniq() |> Enum.sort()}
    end)
  end

  defp partition_services(_), do: {[], []}

  @doc """
  Parses a `CTM_HDR:` line into `{memtotal_kb, ncpu}`, or nil when malformed.
  """
  @spec parse_hdr_line(String.t()) :: {non_neg_integer(), pos_integer()} | nil
  def parse_hdr_line(line) do
    case line |> String.trim() |> String.split(" ", trim: true) do
      ["CTM_HDR:", total_kb_s, ncpu_s] ->
        with {total_kb, ""} <- Integer.parse(total_kb_s),
             {ncpu, ""} <- Integer.parse(ncpu_s),
             true <- ncpu >= 1 do
          {max(total_kb, 0), ncpu}
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc """
  Parses a `CTM:` sample line into a map of raw counters, or nil when malformed.
  """
  @spec parse_ctm_line(String.t()) ::
          %{
            id: String.t(),
            ts_ms: non_neg_integer(),
            mem_bytes: non_neg_integer(),
            file_bytes: non_neg_integer(),
            cpu_usec: non_neg_integer(),
            mem_max_bytes: non_neg_integer(),
            rx_bytes: non_neg_integer(),
            tx_bytes: non_neg_integer()
          }
          | nil
  def parse_ctm_line(line) do
    case line |> String.trim() |> String.split(" ", trim: true) do
      [
        "CTM:",
        id,
        _cpid,
        ts_ms,
        mem_bytes,
        file_bytes,
        cpu_usec,
        mem_max,
        rx,
        tx
      ] ->
        with {:ok, ts_ms} <- int(ts_ms),
             {:ok, mem} <- int(mem_bytes),
             {:ok, file} <- int(file_bytes),
             {:ok, cpu} <- int(cpu_usec),
             {:ok, raw_max} <- int(mem_max),
             {:ok, rx} <- int(rx),
             {:ok, tx} <- int(tx) do
          # cgroup v1 reports unlimited as 2^64-1 (~16EiB); normalize to 0 so
          # the caller falls back to the host total, like `docker stats` does.
          mem_max = if raw_max >= @unlimited_threshold, do: 0, else: raw_max

          %{
            id: id,
            ts_ms: ts_ms,
            mem_bytes: mem,
            file_bytes: file,
            cpu_usec: cpu,
            mem_max_bytes: mem_max,
            rx_bytes: rx,
            tx_bytes: tx
          }
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc """
  Container working set, mirroring `docker stats` MEM USAGE: cgroup usage
  minus the inactive file cache (`inactive_file` on cgroup v2,
  `total_inactive_file` on v1).
  """
  @spec working_set(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def working_set(mem_bytes, file_bytes)
      when is_integer(mem_bytes) and is_integer(file_bytes) do
    max(mem_bytes - file_bytes, 0)
  end

  @doc """
  CPU percent across all host cores over a sample window, matching
  `docker stats` (can exceed 100% for multi-core containers).

  `prev_usec`/`curr_usec` are cgroup cumulative CPU microseconds,
  `dt_ms` the wall-clock milliseconds between samples, `ncpu` the host core count.
  """
  @spec cpu_percent(non_neg_integer(), non_neg_integer(), pos_integer(), pos_integer()) :: float()
  def cpu_percent(prev_usec, curr_usec, dt_ms, ncpu)
      when is_integer(prev_usec) and is_integer(curr_usec) and is_integer(dt_ms) and
             is_integer(ncpu) and dt_ms >= 1 and ncpu >= 1 do
    delta_usec = max(curr_usec - prev_usec, 0)
    # In docker stats, systemDelta = ncpu * elapsed_ns so ncpu cancels out:
    # pct = (delta_cpu_ns / (ncpu * elapsed_ns)) * ncpu * 100 = delta_usec * 100 / (dt_ms * 1_000)
    pct = delta_usec * 100 / (dt_ms * 1_000)
    min(pct, ncpu * 100.0)
  end

  @doc """
  Formats a byte count the way `docker stats` renders units
  (`45.2MiB`, `1.94GiB`, `512KiB`, `123B`).
  """
  @spec format_bytes(non_neg_integer() | nil) :: String.t()
  def format_bytes(nil), do: "--"

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 0 do
    cond do
      bytes >= 1_073_741_824 -> format_unit(bytes / 1_073_741_824) <> "GiB"
      bytes >= 1_048_576 -> format_unit(bytes / 1_048_576) <> "MiB"
      bytes >= 1024 -> format_unit(bytes / 1024) <> "KiB"
      true -> "#{bytes}B"
    end
  end

  def format_bytes(_), do: "--"

  @doc """
  `45.2MiB / 1.94GiB` pair like `docker stats` MEM USAGE; a zero limit means
  unlimited, where Docker shows the host total.
  """
  @spec format_mem_pair(non_neg_integer() | nil, non_neg_integer() | nil) :: String.t()
  def format_mem_pair(used, limit)

  def format_mem_pair(used, limit) when is_integer(limit) and limit > 0 do
    "#{format_bytes(used)} / #{format_bytes(limit)}"
  end

  def format_mem_pair(used, _), do: format_bytes(used)

  @doc """
  CPU text like `docker stats` (`12.34%`).
  """
  @spec format_cpu(float() | nil) :: String.t()
  def format_cpu(nil), do: "--"

  def format_cpu(pct) when is_float(pct) do
    rounded = Float.round(pct, 2)
    :erlang.float_to_binary(rounded, decimals: 2) <> "%"
  end

  def format_cpu(pct) when is_integer(pct), do: format_cpu(pct * 1.0)

  # Renders a scaled value without trailing zeros: 1.94, 45.2, 100.
  defp format_unit(value) do
    rounded = Float.round(value, 2)

    if rounded == :erlang.trunc(rounded) do
      Integer.to_string(:erlang.trunc(rounded))
    else
      :erlang.float_to_binary(rounded, [:compact, decimals: 2])
    end
  end

  defp int(s) do
    case Integer.parse(s) do
      {n, ""} -> {:ok, max(n, 0)}
      _ -> :error
    end
  end
end
