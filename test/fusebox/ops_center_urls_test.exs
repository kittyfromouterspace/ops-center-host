defmodule Fusebox.OpsCenterUrlsTest do
  @moduledoc "B-40: internal OpsCenter URLs first, the configured (public) URL last."
  use ExUnit.Case, async: false

  alias Fusebox.OpsCenterUrls

  setup do
    prev = Application.get_env(:fusebox, :internal_ops_center_urls)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:fusebox, :internal_ops_center_urls, prev),
        else: Application.delete_env(:fusebox, :internal_ops_center_urls)
    end)
  end

  defp internal(urls),
    do:
      Application.put_env(:fusebox, :internal_ops_center_urls, fn path ->
        Enum.map(urls, &(&1 <> path))
      end)

  test "internal URLs come first, then each configured base" do
    internal(["http://172.20.1.5:4000"])

    assert OpsCenterUrls.candidates("/api/internal/x", ["https://ops.example.org"]) == [
             "http://172.20.1.5:4000/api/internal/x",
             "https://ops.example.org/api/internal/x"
           ]
  end

  test "blanks, nils and duplicates are dropped; a trailing slash is handled" do
    internal([])

    assert OpsCenterUrls.candidates("/p", [nil, "", "https://a.example/", "https://a.example"]) ==
             ["https://a.example/p"]
  end

  test "nothing internal and nothing configured is []" do
    internal([])
    assert OpsCenterUrls.candidates("/p", [nil]) == []
  end

  test "an internal lookup that raises contributes nothing" do
    Application.put_env(:fusebox, :internal_ops_center_urls, fn _ -> raise "boom" end)
    assert OpsCenterUrls.candidates("/p", ["https://a.example"]) == ["https://a.example/p"]
  end

  describe "post_first/2" do
    test "stops at the first :ok" do
      parent = self()

      assert :ok ==
               OpsCenterUrls.post_first(["a", "b", "c"], fn url ->
                 send(parent, {:tried, url})
                 if url == "b", do: :ok, else: {:error, url}
               end)

      assert_received {:tried, "a"}
      assert_received {:tried, "b"}
      refute_received {:tried, "c"}
    end

    test "returns the last error when every URL fails" do
      assert {:error, "c"} == OpsCenterUrls.post_first(["a", "b", "c"], &{:error, &1})
    end

    test "no URLs is a missing URL" do
      assert {:error, :missing_url} == OpsCenterUrls.post_first([], fn _ -> :ok end)
    end
  end
end
