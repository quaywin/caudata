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
    for _old in /tmp/.caudata-ctm-*; do
      [ -e "$_old" ] || continue
      _opid="${_old#/tmp/.caudata-ctm-}"
      _opid="${_opid%.tmp}"
      case "$_opid" in ""|*[!0-9]*) continue ;; esac
      [ "$_opid" = "$$" ] && continue
      if [ -d "/proc" ]; then
        [ -d "/proc/$_opid" ] || rm -f "$_old" 2>/dev/null
      else
        kill -0 "$_opid" 2>/dev/null || rm -f "$_old" 2>/dev/null
      fi
    done
    cache="/tmp/.caudata-ctm-$$"
    cache_tmp="$cache.tmp"
    : > "$cache"
    trap 'rm -f "$cache" "$cache_tmp"' EXIT
    trap 'rm -f "$cache" "$cache_tmp"; exit 0' HUP INT TERM PIPE
    ncpu=$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
    case "$ncpu" in ""|*[!0-9]*) ncpu=1 ;; esac
    memtotal=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    if [ -z "$memtotal" ] && command -v sysctl >/dev/null 2>&1; then
      memtotal=$(sysctl -n hw.memsize 2>/dev/null | awk '{printf "%.0f", $1 / 1024}')
    fi
    case "$memtotal" in ""|*[!0-9]*) memtotal=0 ;; esac
    # Check host netns once.
    h_ns=$(readlink /proc/1/ns/net 2>/dev/null || readlink /proc/$$/ns/net 2>/dev/null)

    while true; do
      echo "CTM_HDR: $memtotal $ncpu"
      ts_fallback=$(date +%s 2>/dev/null)
      case "$ts_fallback" in ""|*[!0-9]*) ts_fallback=0 ;; *) ts_fallback=$((ts_fallback * 1000)) ;; esac
      ts="$ts_fallback"
      if [ "$has_docker" = "1" ]; then
        rm -f "$cache_tmp"
        docker ps -q --no-trunc | awk -v cache="$cache" -v cache_out="$cache_tmp" -v h_ns="$h_ns" -v ts_fb="$ts_fallback" '
          function read1(f,   v) {
            v = ""
            if ((getline v < f) <= 0) v = ""
            close(f)
            return v
          }
          function digits_or_zero(s) {
            return (s ~ /^[0-9]+$/ ? s : "0")
          }
          BEGIN {
            q = sprintf("%c", 39)
            while ((getline cline < cache) > 0) {
              n = split(cline, ca, " ")
              if (n >= 3 && ca[1] != "") {
                cpid_map[ca[1]] = ca[2]
                hnet_map[ca[1]] = ca[3]
              }
            }
            close(cache)
            up = read1("/proc/uptime")
            if (up != "") {
              split(up, ua, " ")
              ts = sprintf("%.0f", ua[1] * 1000)
            } else {
              ts = ts_fb
            }
          }
          {
            cid = $1
            if (cid !~ /^[A-Za-z0-9_.-]+$/) next
            cpid = cpid_map[cid]
            hnet = hnet_map[cid]
            cg_file = (cpid ~ /^[1-9][0-9]*$/ ? "/proc/" cpid "/cgroup" : "")
            cg_first = (cg_file != "" ? read1(cg_file) : "")

            if (cg_first == "") {
              cmd = "docker inspect -f " q "{{.State.Pid}} {{.HostConfig.NetworkMode}}" q " " q cid q " 2>/dev/null"
              iline = ""
              if ((cmd | getline iline) <= 0) iline = ""
              close(cmd)
              split(iline, ia, " ")
              cpid = ia[1]
              if (cpid !~ /^[1-9][0-9]*$/) next
              if (ia[2] == "host") {
                hnet = "1"
              } else {
                hnet = "0"
                if (h_ns != "") {
                  rcmd = "readlink /proc/" cpid "/ns/net 2>/dev/null"
                  c_ns = ""
                  if ((rcmd | getline c_ns) <= 0) c_ns = ""
                  close(rcmd)
                  if (c_ns != "" && c_ns == h_ns) hnet = "2"
                }
              }
            }
            if (hnet != "1" && hnet != "2") hnet = "0"
            printf "%s %s %s\\n", cid, cpid, hnet > cache_out

            cg2 = ""; cm = ""; cc = ""
            cg_file = "/proc/" cpid "/cgroup"
            while ((getline l < cg_file) > 0) {
              c1 = index(l, ":")
              if (c1 == 0) continue
              rest = substr(l, c1 + 1)
              c2 = index(rest, ":")
              if (c2 == 0) continue
              chid = substr(l, 1, c1 - 1)
              cctrl = substr(rest, 1, c2 - 1)
              cpath = substr(rest, c2 + 1)
              if (chid == "0" && cg2 == "") cg2 = cpath
              if (("," cctrl ",") ~ /,memory,/ && cm == "") cm = cpath
              if (("," cctrl ",") ~ /,cpuacct,/ && cc == "") cc = cpath
            }
            close(cg_file)

            mem = ""; file = ""; cpu = ""; memmax = ""
            if (cg2 != "") {
              v2_mem = read1("/sys/fs/cgroup" cg2 "/memory.current")
              if (v2_mem != "") {
                mem = v2_mem
                mf = "/sys/fs/cgroup" cg2 "/memory.stat"
                while ((getline l < mf) > 0) {
                  split(l, mp, " ")
                  if (mp[1] == "inactive_file") { file = mp[2]; break }
                }
                close(mf)
                cf = "/sys/fs/cgroup" cg2 "/cpu.stat"
                while ((getline l < cf) > 0) {
                  split(l, cp, " ")
                  if (cp[1] == "usage_usec") { cpu = cp[2]; break }
                }
                close(cf)
                memmax = read1("/sys/fs/cgroup" cg2 "/memory.max")
              }
            }

            if (mem == "" && cm != "") {
              v1_mem = read1("/sys/fs/cgroup/memory" cm "/memory.usage_in_bytes")
              if (v1_mem != "") {
                mem = v1_mem
                t_if = ""; i_if = ""
                mf = "/sys/fs/cgroup/memory" cm "/memory.stat"
                while ((getline l < mf) > 0) {
                  split(l, mp, " ")
                  if (mp[1] == "total_inactive_file") t_if = mp[2]
                  else if (mp[1] == "inactive_file") i_if = mp[2]
                }
                close(mf)
                file = (t_if != "" ? t_if : i_if)
                memmax = read1("/sys/fs/cgroup/memory" cm "/memory.limit_in_bytes")
              }
            }

            if (cpu == "") {
              cc_use = (cc != "" ? cc : cg2)
              if (cc_use != "") {
                cpu_ns = read1("/sys/fs/cgroup/cpuacct" cc_use "/cpuacct.usage")
                if (cpu_ns ~ /^[0-9]+$/) cpu = sprintf("%.0f", cpu_ns / 1000)
              }
            }

            if (memmax == "max") memmax = "0"
            mem = digits_or_zero(mem)
            file = digits_or_zero(file)
            cpu = digits_or_zero(cpu)
            memmax = digits_or_zero(memmax)

            rx = 0; tx = 0
            if (hnet == "0") {
              nf = "/proc/" cpid "/net/dev"
              while ((getline l < nf) > 0) {
                col = index(l, ":")
                if (col == 0) continue
                iface = substr(l, 1, col - 1)
                gsub(/^[ \\t]+/, "", iface)
                if (iface == "" || iface ~ /^(lo|docker|veth|br-)/) continue
                nrest = substr(l, col + 1)
                sub(/^[ \\t]+/, "", nrest)
                split(nrest, np, /[ \\t]+/)
                if (np[1] ~ /^[0-9]+$/) rx += np[1] + 0
                if (np[9] ~ /^[0-9]+$/) tx += np[9] + 0
              }
              close(nf)
            }

            printf "CTM: %s %s %s %s %s %s %s %.0f %.0f\\n", cid, cpid, ts, mem, file, cpu, memmax, rx, tx
          }
          END { close(cache_out) }
        '
        if [ -f "$cache_tmp" ]; then
          mv -f "$cache_tmp" "$cache" 2>/dev/null
        else
          : > "$cache"
        fi
      fi

      if [ "$has_systemd" = "1" ]; then
        if [ -r /proc/uptime ]; then
          ts=$(awk '{printf "%.0f", $1 * 1000}' /proc/uptime 2>/dev/null)
          case "$ts" in ""|*[!0-9]*) ts="$ts_fallback" ;; esac
        fi
        systemctl show --property=Id,ActiveState,ControlGroup,MemoryCurrent,MemoryMax,CPUUsageNSec --no-pager $systemd_units 2>/dev/null | awk -F= -v ts="$ts" '
          function read1(f,   v) {
            v = ""
            if ((getline v < f) <= 0) v = ""
            close(f)
            return v
          }
          function digits_or_zero(s) {
            return (s ~ /^[0-9]+$/ ? s : "0")
          }
          function emit(   smem, sfile, scpu_u, smax, mf, cf, l, p) {
            if (id != "" && act == "active") {
              smem = digits_or_zero(mc)
              smax = digits_or_zero(mm)
              sfile = "0"
              scpu_u = (cn ~ /^[0-9]+$/ ? sprintf("%.0f", cn / 1000) : "0")
              if (cg != "") {
                cg_mem = read1("/sys/fs/cgroup" cg "/memory.current")
                if (cg_mem != "") {
                  smem = digits_or_zero(cg_mem)
                  mf = "/sys/fs/cgroup" cg "/memory.stat"
                  while ((getline l < mf) > 0) {
                    split(l, p, " ")
                    if (p[1] == "inactive_file") { sfile = digits_or_zero(p[2]); break }
                  }
                  close(mf)
                  cf = "/sys/fs/cgroup" cg "/cpu.stat"
                  while ((getline l < cf) > 0) {
                    split(l, p, " ")
                    if (p[1] == "usage_usec") { scpu_u = digits_or_zero(p[2]); break }
                  }
                  close(cf)
                }
              }
              if (smem != "0") {
                printf "CTM: systemd:%s 0 %s %s %s %s %s 0 0\\n", id, ts, smem, sfile, scpu_u, smax
              }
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
        '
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
