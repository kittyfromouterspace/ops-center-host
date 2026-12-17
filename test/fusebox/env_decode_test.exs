defmodule Fusebox.EnvDecodeTest do
  @moduledoc """
  B-1484: the READ half of the env-file codec.

  The WRITE half lives in ops_center (`EnvBuilder.shell_quote/1`). These tests
  pin the read half to the *shell's* semantics rather than to whatever the
  writer happens to emit today, because the writer has now changed twice: it
  quoted nothing, then double-quoted values with metacharacters, then (B-1456)
  single-quoted everything. A reader that tracks the current writer breaks on
  the next change; a reader that implements `set -a; . file` does not.
  """
  use ExUnit.Case, async: true

  alias Fusebox.Env

  describe "decode_value/1 — the codec ops_center writes today (B-1456)" do
    test "single-quoted values decode to the bare value" do
      assert Env.decode_value(~S('ingest')) == "ingest"

      assert Env.decode_value(
               ~S('17e3bc4a8fa76bd07cf6ef81d97c9af797baf759028dd89c07ffa2a5ef9209f5')
             ) ==
               "17e3bc4a8fa76bd07cf6ef81d97c9af797baf759028dd89c07ffa2a5ef9209f5"
    end

    test "the '\\'' escape round-trips a value containing a single quote" do
      # ops_center emits: "'" <> String.replace(value, "'", ~S('\'')) <> "'"
      assert Env.decode_value(~S('it'\''s')) == "it's"
    end

    test "shell metacharacters inside single quotes stay literal" do
      assert Env.decode_value(~S['p$a;s&w|o(r)d`x`']) == ~S[p$a;s&w|o(r)d`x`]
      assert Env.decode_value(~S['$(whoami)']) == ~S[$(whoami)]
    end
  end

  describe "decode_value/1 — the codecs ops_center used to write" do
    test "bare values are unchanged (pre-quoting era)" do
      assert Env.decode_value("ingest") == "ingest"
      assert Env.decode_value("4000") == "4000"
    end

    test "double-quoted values decode to the bare value (the B-1456 predecessor)" do
      assert Env.decode_value(~S("abcdef1234")) == "abcdef1234"
      assert Env.decode_value(~S("two words")) == "two words"
    end

    test "a backslash-escaped quote inside double quotes decodes to the quote" do
      assert Env.decode_value(~S("say \"hi\"")) == ~S(say "hi")
    end
  end

  describe "decode_value/1 — hostile and degenerate input" do
    test "surrounding whitespace is trimmed" do
      assert Env.decode_value("  'ingest'  ") == "ingest"
      assert Env.decode_value("\tingest\n") == "ingest"
    end

    test "an unterminated quote yields what was read rather than raising" do
      assert Env.decode_value("'ingest") == "ingest"
      assert Env.decode_value(~S("ingest)) == "ingest"
    end

    test "an interior quote is not treated as a delimiter for the whole value" do
      # `a'b'c` is what a shell would read as `abc` — the quotes delimit a run.
      assert Env.decode_value(~S(a'b'c)) == "abc"
    end

    test "empty and quote-only values decode to an empty string" do
      assert Env.decode_value("") == ""
      assert Env.decode_value("''") == ""
      assert Env.decode_value(~S("")) == ""
    end

    test "non-binary input is coerced, not crashed on" do
      assert Env.decode_value(nil) == ""
      assert Env.decode_value(4000) == "4000"
    end

    test "non-UTF-8 bytes survive the scan" do
      assert Env.decode_value(<<?', 0xFF, 0xFE, ?'>>) == <<0xFF, 0xFE>>
    end
  end

  describe "value_from/2" do
    @env """
    ARTIFACT_HASH='0948c7874f2680fea7b59244d486a88b8f9365c371506f2dd1029a6de0704127'
    CONFIG_HASH='17e3bc4a8fa76bd07cf6ef81d97c9af797baf759028dd89c07ffa2a5ef9209f5'
    PLACEMENT_NAME='ingest'
    PORT='4000'
    BLANK=
    EMPTY_QUOTED=''
    """

    test "reads each key decoded" do
      assert Env.value_from(@env, "PLACEMENT_NAME") == "ingest"
      assert Env.value_from(@env, "PORT") == "4000"

      assert Env.value_from(@env, "CONFIG_HASH") ==
               "17e3bc4a8fa76bd07cf6ef81d97c9af797baf759028dd89c07ffa2a5ef9209f5"
    end

    test "a missing key is nil" do
      assert Env.value_from(@env, "NOPE") == nil
    end

    test "an empty value is nil, so a blank line never reads as an observation of \"\"" do
      assert Env.value_from(@env, "BLANK") == nil
      assert Env.value_from(@env, "EMPTY_QUOTED") == nil
    end

    test "a value containing = is kept whole" do
      assert Env.value_from("DATABASE_URL='postgres://u:p@h/db?a=b'", "DATABASE_URL") ==
               "postgres://u:p@h/db?a=b"
    end

    test "a key is matched exactly, not by prefix" do
      contents = "PORT_EXTRA='9999'\nPORT='4000'\n"
      assert Env.value_from(contents, "PORT") == "4000"
    end
  end
end
