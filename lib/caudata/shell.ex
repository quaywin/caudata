defmodule Caudata.Shell do
  @moduledoc """
  Shared POSIX shell quoting and sudo-wrapping helpers for remote SSH and local execution.
  """

  @doc """
  Safely quotes an argument for POSIX `sh` using single quotes so no parameter
  expansion, command substitution, or globbing can occur.
  """
  @spec quote_arg(String.Chars.t() | nil) :: String.t()
  def quote_arg(nil), do: "''"

  def quote_arg(value) do
    str = to_string(value)
    "'" <> String.replace(str, "'", "'\\''") <> "'"
  end

  @doc """
  Wraps an inner POSIX `sh` script in `sh -c "..."` so non-POSIX login shells
  (such as fish or zsh) execute the inner script predictably.
  """
  @spec wrap_subshell(String.t()) :: String.t()
  def wrap_subshell(inner_script) when is_binary(inner_script) do
    escaped_for_dq =
      inner_script
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("$", "\\$")
      |> String.replace("`", "\\`")

    "exec sh -c \"#{escaped_for_dq}\""
  end

  @doc """
  Wraps a command with `sudo` when available (using `password` via stdin if provided,
  or `sudo -n` otherwise), falling back to plain `sh -c`.
  """
  @spec wrap_sudo(String.t(), String.t() | nil) :: String.t()
  def wrap_sudo(cmd, password \\ nil) when is_binary(cmd) do
    escaped_cmd = String.replace(cmd, "'", "'\\''")

    inner_script =
      if is_binary(password) and password != "" do
        escaped_password = String.replace(password, "'", "'\\''")

        "if command -v sudo >/dev/null 2>&1; then " <>
          "printf '%s\\n' '#{escaped_password}' | sudo -S -p '' sh -c '#{escaped_cmd}' 2>/dev/null || sh -c '#{escaped_cmd}'; " <>
          "else sh -c '#{escaped_cmd}'; fi"
      else
        "if command -v sudo >/dev/null 2>&1; then " <>
          "sudo -n sh -c '#{escaped_cmd}' 2>/dev/null || sh -c '#{escaped_cmd}'; " <>
          "else sh -c '#{escaped_cmd}'; fi"
      end

    wrap_subshell(inner_script)
  end

  @default_heartbeat_timeout_s 60

  @doc """
  Wraps a long-running streaming command without `sudo`, adding a stdin-EOF and
  heartbeat-timeout watchdog plus signal trap (and `setsid` process-group
  termination when available) so the remote child process tree exits promptly
  when the SSH channel closes or goes half-open (e.g. laptop sleep / Wi-Fi drop).
  """
  @spec wrap_supervised(String.t(), pos_integer()) :: String.t()
  def wrap_supervised(base_cmd, heartbeat_timeout_s \\ @default_heartbeat_timeout_s)
      when is_binary(base_cmd) and is_integer(heartbeat_timeout_s) and heartbeat_timeout_s > 0 do
    supervisor = supervised_inner_script(base_cmd, heartbeat_timeout_s)
    escaped_supervisor = String.replace(supervisor, "'", "'\\''")

    inner_script =
      "_w=0; if [ -p /dev/stdin ] || [ -S /dev/stdin ]; then _w=1; fi; " <>
        "exec sh -c '#{escaped_supervisor}' _ \"$_w\""

    wrap_subshell(inner_script)
  end

  @doc """
  Wraps a long-running streaming command with `sudo`, a signal trap, `setsid`
  process-group termination when available, and a stdin-EOF / heartbeat-timeout
  watchdog inside the privileged shell so the remote child process tree exits
  promptly when the SSH channel closes or goes half-open (even across `fish`
  login shells and `sudo`).
  """
  @spec wrap_supervised_sudo(String.t(), String.t() | nil, pos_integer()) :: String.t()
  def wrap_supervised_sudo(
        base_cmd,
        password \\ nil,
        heartbeat_timeout_s \\ @default_heartbeat_timeout_s
      )
      when is_binary(base_cmd) and is_integer(heartbeat_timeout_s) and heartbeat_timeout_s > 0 do
    supervisor = supervised_inner_script(base_cmd, heartbeat_timeout_s)
    escaped_supervisor = String.replace(supervisor, "'", "'\\''")

    inner_script =
      if is_binary(password) and password != "" do
        escaped_password = String.replace(password, "'", "'\\''")

        "_w=0; if [ -p /dev/stdin ] || [ -S /dev/stdin ]; then _w=1; fi; " <>
          "_sup='#{escaped_supervisor}'; " <>
          "if [ \"$(id -u)\" = \"0\" ]; then " <>
          "exec sh -c \"$_sup\" _ \"$_w\"; " <>
          "elif command -v sudo >/dev/null 2>&1; then " <>
          "if sudo -n true 2>/dev/null; then " <>
          "exec sudo -n sh -c \"$_sup\" _ \"$_w\"; " <>
          "elif printf '%s\\n' '#{escaped_password}' | sudo -S -p '' true 2>/dev/null; then " <>
          "if sudo -n true 2>/dev/null; then " <>
          "exec sudo -n sh -c \"$_sup\" _ \"$_w\"; " <>
          "elif [ \"$_w\" = \"1\" ]; then " <>
          "_d=$(mktemp -d 2>/dev/null || { _td=\"/tmp/.caudata-in-$$\"; umask 077; mkdir \"$_td\" 2>/dev/null && printf '%s' \"$_td\"; }); " <>
          "if [ -n \"$_d\" ] && (umask 077; mkfifo \"$_d/in\" 2>/dev/null); then " <>
          "exec 4<&0; " <>
          "_fp=\"\"; _sp=\"\"; " <>
          "trap 'rm -rf \"$_d\" 2>/dev/null; [ -n \"$_fp\" ] && kill \"$_fp\" 2>/dev/null; [ -n \"$_sp\" ] && kill \"$_sp\" 2>/dev/null' EXIT HUP INT TERM; " <>
          "(printf '%s\\n' '#{escaped_password}'; while IFS= read -r _cl; do printf '\\n'; done) <&4 > \"$_d/in\" 2>/dev/null & _fp=$!; " <>
          "exec 3<\"$_d/in\"; rm -rf \"$_d\"; exec 4<&-; " <>
          "sudo -S -p '' sh -c \"$_sup\" _ 1 <&3 & _sp=$!; " <>
          "exec 3<&-; " <>
          "wait \"$_sp\" 2>/dev/null; _rc=$?; " <>
          "trap - EXIT; kill \"$_fp\" 2>/dev/null; wait \"$_fp\" 2>/dev/null; exit \"$_rc\"; " <>
          "else [ -n \"$_d\" ] && rm -rf \"$_d\"; printf '%s\\n' '#{escaped_password}' | sudo -S -p '' sh -c \"$_sup\" _ 0; fi; " <>
          "else printf '%s\\n' '#{escaped_password}' | sudo -S -p '' sh -c \"$_sup\" _ 0; fi; " <>
          "else exec sh -c \"$_sup\" _ \"$_w\"; fi; " <>
          "else exec sh -c \"$_sup\" _ \"$_w\"; fi"
      else
        "_w=0; if [ -p /dev/stdin ] || [ -S /dev/stdin ]; then _w=1; fi; " <>
          "_sup='#{escaped_supervisor}'; " <>
          "if [ \"$(id -u)\" = \"0\" ]; then " <>
          "exec sh -c \"$_sup\" _ \"$_w\"; " <>
          "elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then " <>
          "exec sudo -n sh -c \"$_sup\" _ \"$_w\"; " <>
          "else exec sh -c \"$_sup\" _ \"$_w\"; fi"
      end

    wrap_subshell(inner_script)
  end

  defp supervised_inner_script(base_cmd, heartbeat_timeout_s) do
    escaped_cmd = String.replace(base_cmd, "'", "'\\''")
    hb = Integer.to_string(heartbeat_timeout_s)

    "_w=\"${1:-0}\"; " <>
      "_pg=0; " <>
      "if command -v setsid >/dev/null 2>&1; then " <>
      "_pg=1; setsid sh -c '#{escaped_cmd}' </dev/null & " <>
      "else sh -c '#{escaped_cmd}' </dev/null & fi; " <>
      "_cp=$!; " <>
      "_kc() { if [ \"$_pg\" = \"1\" ]; then kill \"-$1\" \"-$_cp\" 2>/dev/null || kill \"-$1\" \"$_cp\" 2>/dev/null; else kill \"-$1\" \"$_cp\" 2>/dev/null; fi; }; " <>
      "_wp=\"\"; " <>
      "if [ \"$_w\" = \"1\" ]; then " <>
      "exec 4<&0; " <>
      "(_tp=\"\"; " <>
      "trap '[ -n \"$_tp\" ] && { kill \"$_tp\" 2>/dev/null; wait \"$_tp\" 2>/dev/null; }; exit 0' HUP INT TERM; " <>
      "(read -t 1 </dev/null) 2>/dev/null; _rt=$?; " <>
      "if [ \"$_rt\" != \"2\" ]; then " <>
      "while IFS= read -t #{hb} -r _cl; do :; done; " <>
      "elif command -v timeout >/dev/null 2>&1; then " <>
      "while :; do timeout #{hb} sh -c 'IFS= read -r _cl' <&4 & _tp=$!; wait \"$_tp\" || { _tp=\"\"; break; }; _tp=\"\"; done; " <>
      "else " <>
      "while IFS= read -r _cl; do :; done; " <>
      "fi; " <>
      "exec 4<&-; " <>
      "kill -0 \"$_cp\" 2>/dev/null || exit 0; " <>
      "if [ \"$_pg\" = \"1\" ]; then " <>
      "kill -TERM \"-$_cp\" 2>/dev/null || kill -TERM \"$_cp\" 2>/dev/null; " <>
      "sleep 2 & _tp=$!; wait \"$_tp\"; _tp=\"\"; " <>
      "kill -0 \"$_cp\" 2>/dev/null && { kill -KILL \"-$_cp\" 2>/dev/null || kill -KILL \"$_cp\" 2>/dev/null; }; " <>
      "else " <>
      "kill -TERM \"$_cp\" 2>/dev/null; " <>
      "sleep 2 & _tp=$!; wait \"$_tp\"; _tp=\"\"; " <>
      "kill -0 \"$_cp\" 2>/dev/null && kill -KILL \"$_cp\" 2>/dev/null; " <>
      "fi) <&4 >/dev/null 2>&1 & _wp=$!; exec 4<&-; fi; " <>
      "_sig=0; " <>
      "trap '_sig=1; _kc TERM' HUP INT TERM; " <>
      "trap '[ -n \"$_wp\" ] && kill \"$_wp\" 2>/dev/null; _kc TERM' EXIT; " <>
      "wait \"$_cp\" 2>/dev/null; _rc=$?; " <>
      "if [ \"$_sig\" = \"1\" ] && kill -0 \"$_cp\" 2>/dev/null; then sleep 1; kill -0 \"$_cp\" 2>/dev/null && _kc KILL; fi; " <>
      "[ -n \"$_wp\" ] && kill \"$_wp\" 2>/dev/null && wait \"$_wp\" 2>/dev/null; " <>
      "trap - EXIT; if [ \"$_sig\" = \"1\" ]; then _kc TERM; fi; exit \"$_rc\""
  end
end
