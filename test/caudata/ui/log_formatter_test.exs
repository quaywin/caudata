defmodule Caudata.UI.LogFormatterTest do
  use ExUnit.Case, async: true

  alias Caudata.UI.LogFormatter

  test "formats info log with bracket level" do
    spans = LogFormatter.format_line("2026-06-08 12:00:00 [info]   message with leading spaces")
    assert [ts, lvl, msg] = spans
    assert ts.content == "2026-06-08 12:00:00 "
    assert ts.style.fg == :dark_gray
    assert lvl.content == "[INFO] "
    assert lvl.style.fg == :green
    assert :bold in lvl.style.modifiers
    assert msg.content == "  message with leading spaces"
    assert msg.style.fg == :white
  end

  test "formats warn log with colon level" do
    spans = LogFormatter.format_line("2026-06-08 15:33:22 ERROR: Database error")
    assert [ts, lvl, msg] = spans
    assert ts.content == "2026-06-08 15:33:22 "
    assert lvl.content == "ERROR: "
    assert lvl.style.fg == :red
    assert msg.content == "Database error"
  end

  test "formats plain message without structured level or timestamp" do
    spans = LogFormatter.format_line("Just a plain message")
    assert [msg] = spans
    assert msg.content == "Just a plain message"
    assert msg.style.fg == :white
  end

  test "wrap_spans/2 wraps on word boundaries preserving token integrity and styles" do
    alias Caudata.UI.ViewHelper
    alias ExRatatui.Text.Span
    alias ExRatatui.Style

    spans = [
      Span.new("2026-06-08 12:00:00 ", style: %Style{fg: :dark_gray}),
      Span.new("[info] ", style: %Style{fg: :green}),
      Span.new("Hello world message", style: %Style{fg: :white})
    ]

    # Word-boundary wrap at width = 25 keeps "[info]" and words intact:
    # Line 1: "2026-06-08 12:00:00 " (20)
    # Line 2: "[info] " (7) + "Hello world " (12) = 19
    # Line 3: "message" (7)
    wrapped = ViewHelper.wrap_spans(spans, 25)
    assert length(wrapped) == 3

    [line1, line2, line3] = wrapped
    assert [s1] = line1
    assert s1.content == "2026-06-08 12:00:00 "
    assert s1.style.fg == :dark_gray

    assert [s2, s3] = line2
    assert s2.content == "[info] "
    assert s2.style.fg == :green
    assert s3.content == "Hello world "
    assert s3.style.fg == :white

    assert [s4] = line3
    assert s4.content == "message"
    assert s4.style.fg == :white

    # Hard-wrap mode (word_wrap: false) still splits strictly by column width
    hard_wrapped = Caudata.Native.wrap_spans(spans, 25, false)
    assert length(hard_wrapped) == 2
    assert Enum.map_join(Enum.at(hard_wrapped, 0), & &1.content) == "2026-06-08 12:00:00 [info"
    assert Enum.map_join(Enum.at(hard_wrapped, 1), & &1.content) == "] Hello world message"
  end

  describe "Stage 1: JSON Log Parser" do
    test "parses structured info JSON log" do
      json_line =
        ~s({"level":"info","timestamp":"2026-06-08 12:00:00","message":"Server booted","port":4000})

      {spans, is_error, _level} = LogFormatter.format_line_with_meta(json_line)

      refute is_error
      contents = Enum.map(spans, & &1.content)
      assert "level=" in contents or "[INFO]" in contents
      assert "Server booted" in contents
      assert "4000" in contents
    end

    test "parses error JSON log and flags is_error" do
      json_line = ~s({"severity":"ERROR","msg":"Database timeout","error":"ETIMEDOUT"})
      {spans, is_error, _level} = LogFormatter.format_line_with_meta(json_line)

      assert is_error
      contents = Enum.map(spans, & &1.content)
      assert "[ERROR]" in contents
      assert "Database timeout" in contents
      assert "ETIMEDOUT" in contents
    end

    test "handles nested JSON map/list values" do
      json_line = ~s({"level":"debug","message":"Event dispatched","meta":{"active":true}})
      {_spans, is_error, _level} = LogFormatter.format_line_with_meta(json_line)

      refute is_error
    end

    test "parses container prefixed JSON logs" do
      prefixed_line =
        ~s(2026-08-04T10:15:00Z stdout F {"level":"info","message":"App started","port":4000})

      {spans, is_error, _level} = LogFormatter.format_line_with_meta(prefixed_line)

      refute is_error
      contents = Enum.map(spans, & &1.content)
      assert "App started" in contents
      assert "4000" in contents
    end

    test "supports alternative message keys like event or payload" do
      json_line = ~s({"level":"info","event":"User login successful","user_id":123})
      {spans, is_error, _level} = LogFormatter.format_line_with_meta(json_line)

      refute is_error
      contents = Enum.map(spans, & &1.content)
      assert "[INFO]" in contents
      assert "User login successful" in contents
      assert "123" in contents
    end
  end

  describe "Stage 2: Logfmt Parser" do
    test "parses key-value logfmt log in-place" do
      logfmt = ~s(ts="2026-06-08 12:00:00" level=info msg="User login" user_id=42 duration=15ms)
      {spans, is_error, _level} = LogFormatter.format_line_with_meta(logfmt)

      refute is_error
      contents = Enum.map(spans, & &1.content)
      assert "ts=" in contents
      assert "2026-06-08 12:00:00" in contents
      assert "[INFO]" in contents
      assert "User login" in contents
      assert "42" in contents
      assert "15ms" in contents
    end

    test "flags error logfmt based on status 500 or error level" do
      logfmt = ~s(level=error msg="Internal error" status=500)
      {_spans, is_error, _level} = LogFormatter.format_line_with_meta(logfmt)

      assert is_error
    end
  end

  describe "Stage 4: Sub-Highlighter" do
    test "highlights HTTP method, path, status, duration, IP, and UUID" do
      line = "GET /api/v1/checkout 200 120ms 192.168.1.1 550e8400-e29b-44d4-a716-446655440000"
      spans = LogFormatter.sub_highlight(line)

      contents = Enum.map(spans, & &1.content)
      assert "GET" in contents
      assert "200" in contents
      assert "120ms" in contents
      assert "192.168.1.1" in contents
      assert "550e8400-e29b-44d4-a716-446655440000" in contents

      get_span = Enum.find(spans, &(&1.content == "GET"))
      assert get_span.style.fg == :blue
      assert :bold in get_span.style.modifiers

      status_span = Enum.find(spans, &(&1.content == "200"))
      assert status_span.style.fg == :green

      dur_span = Enum.find(spans, &(&1.content == "120ms"))
      assert dur_span.style.fg == :cyan

      ip_span = Enum.find(spans, &(&1.content == "192.168.1.1"))
      assert ip_span.style.fg == :magenta

      uuid_span = Enum.find(spans, &(&1.content == "550e8400-e29b-44d4-a716-446655440000"))
      assert uuid_span.style.fg == :dark_gray
    end

    test "highlights HTTP error status codes (4xx yellow, 5xx red bold)" do
      spans_404 = LogFormatter.sub_highlight("GET /missing 404")
      span_404 = Enum.find(spans_404, &(&1.content == "404"))
      assert span_404.style.fg == :yellow

      spans_500 = LogFormatter.sub_highlight("POST /crash 500")
      span_500 = Enum.find(spans_500, &(&1.content == "500"))
      assert span_500.style.fg == :red
      assert :bold in span_500.style.modifiers
    end

    test "highlights all IP variants (IPv4, IPv4 with port, IPv4 CIDR, IPv6, IPv6 CIDR, bracketed IPv6 with port, ::/0, ::)" do
      line =
        "Conn from 192.168.1.1 172.16.0.1:8080 10.0.0.0/8 2001:db8::1 fe80::/10 [2001:db8::1]:443 ::/0 ::"

      spans = LogFormatter.sub_highlight(line)

      ip_spans = Enum.filter(spans, &(&1.style.fg == :magenta))
      contents = Enum.map(ip_spans, & &1.content)

      assert "192.168.1.1" in contents
      assert "172.16.0.1:8080" in contents
      assert "10.0.0.0/8" in contents
      assert "2001:db8::1" in contents
      assert "fe80::/10" in contents
      assert "[2001:db8::1]:443" in contents
      assert "::/0" in contents
      assert "::" in contents
    end

    test "sanitizes trailing quotes and punctuation from URL and Path tokens" do
      line =
        ~s("1" => "https://dns.quaywin.com/assets/js/app.js?vsn=d", "file" => "/api/v1/checkout",)

      spans = LogFormatter.sub_highlight(line)

      url_span =
        Enum.find(spans, &(&1.content == "https://dns.quaywin.com/assets/js/app.js?vsn=d"))

      assert url_span != nil
      assert url_span.style.fg == :magenta

      path_span = Enum.find(spans, &(&1.content == "/api/v1/checkout"))
      assert path_span != nil
      assert path_span.style.fg == :cyan

      reconstituted = Enum.map_join(spans, "", & &1.content)
      assert reconstituted == line
    end

    test "evaluates is_error comprehensively across JSON, Logfmt, General, Exceptions and Panics" do
      assert elem(LogFormatter.format_line_with_meta(~s({"level":"error","msg":"Failed"})), 1) ==
               true

      assert elem(LogFormatter.format_line_with_meta(~s({"status":500,"msg":"Server Error"})), 1) ==
               true

      assert elem(LogFormatter.format_line_with_meta(~s({"status":"502","msg":"Bad Gateway"})), 1) ==
               true

      assert elem(
               LogFormatter.format_line_with_meta(
                 ~s(ts=12:00:00 level=warn err="connection refused")
               ),
               1
             ) == true

      assert elem(
               LogFormatter.format_line_with_meta(
                 ~s(ts=12:00:00 status=503 msg="Service Unavailable")
               ),
               1
             ) == true

      assert elem(
               LogFormatter.format_line_with_meta(
                 "2026-08-04 10:00:00 [info] GET /checkout 500 120ms"
               ),
               1
             ) == true

      assert elem(
               LogFormatter.format_line_with_meta(
                 "2026-08-04 10:00:00 [info] ** (RuntimeError) crash"
               ),
               1
             ) == true

      assert elem(
               LogFormatter.format_line_with_meta("panic: runtime error: index out of range"),
               1
             ) == true

      refute elem(
               LogFormatter.format_line_with_meta(
                 "2026-08-04 10:00:00 [info] GET /checkout 200 15ms"
               ),
               1
             )
    end

    test "avoids false positive is_error for null/false error keys or info level logs with casual mentions" do
      # JSON logs with null/false/empty error fields
      refute elem(
               LogFormatter.format_line_with_meta(
                 ~s({"level":"info","error":null,"msg":"Operation successful"})
               ),
               1
             )

      refute elem(
               LogFormatter.format_line_with_meta(
                 ~s({"level":"info","err":false,"msg":"No error occurred"})
               ),
               1
             )

      refute elem(LogFormatter.format_line_with_meta(~s({"level":"info","exception":""})), 1)

      # Logfmt with empty error
      refute elem(LogFormatter.format_line_with_meta(~s(level=info msg="Completed" err="")), 1)

      # Info level log mentioning keywords casually
      refute elem(
               LogFormatter.format_line_with_meta(
                 "2026-08-04 10:00:00 [info] Handled exception recovery gracefully"
               ),
               1
             )

      nginx_log =
        """
        1.52.163.41 - - [04/Aug/2026:10:05:39 +0000] "POST /wp-admin/admin-ajax.php HTTP/1.1" 200 571 "https://dev.tram520.com/wp-admin/post.php?post=85288&action=edit" "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36"
        """
        |> String.trim()

      refute elem(LogFormatter.format_line_with_meta(nginx_log), 1)
    end

    test "handles numeric levels, MongoDB severity, stacktraces, and expanded error keys" do
      # Bunyan / Syslog numeric error levels
      assert elem(
               LogFormatter.format_line_with_meta(
                 ~s({"level":50,"msg":"Database connection failed"})
               ),
               1
             ) == true

      assert elem(LogFormatter.format_line_with_meta(~s({"level":60,"msg":"Fatal crash"})), 1) ==
               true

      # MongoDB short severity E (Error) and F (Fatal)
      assert elem(LogFormatter.format_line_with_meta(~s({"s":"E","msg":"Mongo error"})), 1) ==
               true

      # Extra JSON error keys: stack, stacktrace, cause, error_message
      assert elem(
               LogFormatter.format_line_with_meta(
                 ~s({"level":"info","stack":"Error: connect ECONNREFUSED"})
               ),
               1
             ) == true

      assert elem(LogFormatter.format_line_with_meta(~s({"level":"info","cause":"Disk full"})), 1) ==
               true

      # Stacktrace lines without explicit log level
      assert elem(LogFormatter.format_line_with_meta("Traceback (most recent call last):"), 1) ==
               true

      assert elem(
               LogFormatter.format_line_with_meta("Caused by: java.lang.NullPointerException"),
               1
             ) == true

      assert elem(LogFormatter.format_line_with_meta("stack backtrace:"), 1) == true
    end

    test "accurately formats Nginx access log with status colors, bytes, duration, and user-agent" do
      line =
        ~S"""
        172.22.0.2 - - [08/Sep/2026:02:18:15 +0000] "GET /wp-json/unlock/v1/device-codes?email=diepnguyenkieu1988%40gmail.com HTTP/1.1" 200 580 74ms "-" "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36 Edg/151.0.0.0"
        """
        |> String.trim()

      {spans, is_error, level} = LogFormatter.format_line_with_meta(line)

      assert is_error == false
      assert level == 2

      # Status 200 is green
      span_200 = Enum.find(spans, &(&1.content == "200"))
      assert span_200 != nil
      assert span_200.style.fg == :green

      # Bytes 580 is white, NOT red
      span_580 = Enum.find(spans, &(String.trim(&1.content) == "580"))
      assert span_580 != nil
      assert span_580.style.fg == :white

      # 537 is NOT treated as a status code (no red span with 537)
      refute Enum.any?(spans, &(&1.style.fg == :red and String.contains?(&1.content, "537")))

      # 151.0.0.0 in user agent is NOT treated as an IP (no magenta span with 151.0.0.0)
      refute Enum.any?(
               spans,
               &(&1.style.fg == :magenta and String.contains?(&1.content, "151.0.0.0"))
             )
    end
  end
end
