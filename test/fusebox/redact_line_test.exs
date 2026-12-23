defmodule Fusebox.RedactLineTest do
  @moduledoc "B-5179: free-text redaction for guest console lines (best effort)."
  use ExUnit.Case, async: true

  import Fusebox.Redact, only: [redact_line: 1]

  test "ordinary lines are unchanged" do
    for line <- [
          "[info] GET /api/addon/manifest 200 in 3ms",
          "Starting nginx: ok",
          "user=alice logged in from 192.0.2.4",
          "tokens used: 12"
        ] do
      assert redact_line(line) == line
    end
  end

  test "ANSI escapes and control characters are removed, tabs kept" do
    assert redact_line("\e[22m\e[1;31mERR\e[0m\tdone\r\a") == "ERR\tdone"
  end

  test "values after sensitive keys" do
    assert redact_line("DB_PASSWORD=hunter2") == "DB_PASSWORD=[REDACTED]"
    assert redact_line("export API_KEY='abc def'") == "export API_KEY=[REDACTED]"

    assert redact_line(~s({"secret_key_base": "abc123", "n": 1})) ==
             ~s({"secret_key_base": "[REDACTED]", "n": 1})

    assert redact_line("+ export AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI") ==
             "+ export AWS_SECRET_ACCESS_KEY=[REDACTED]"

    assert redact_line("client_secret: s3cr3t more") == "client_secret: [REDACTED] more"
  end

  test "authorization headers" do
    assert redact_line("Authorization: Bearer abc.def-ghi") == "Authorization: Bearer [REDACTED]"
    assert redact_line("authorization: Basic dXNlcjpwYXNz") == "authorization: Basic [REDACTED]"
  end

  test "passwords in URLs" do
    assert redact_line("connecting to postgres://app:pw0rd@db.internal:5432/app") ==
             "connecting to postgres://app:[REDACTED]@db.internal:5432/app"
  end

  test "well-known token shapes" do
    jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2lnbmF0dXJlLXZhbHVl"
    assert redact_line("got #{jwt} back") == "got [REDACTED] back"
    assert redact_line("ghp_" <> String.duplicate("a", 36)) == "[REDACTED]"
    # Built at runtime so secret scanners don't flag the fake key id.
    assert redact_line("key " <> "AKIA" <> String.duplicate("Q", 16) <> " used") ==
             "key [REDACTED] used"

    assert redact_line("sk-" <> String.duplicate("Z", 30)) == "[REDACTED]"
  end

  test "PEM private key lines" do
    assert redact_line("-----BEGIN OPENSSH PRIVATE KEY-----") == "[REDACTED]"
    assert redact_line(String.duplicate("QUJD", 16)) == "[REDACTED]"
  end
end
