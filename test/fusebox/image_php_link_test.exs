defmodule Fusebox.ImagePhpLinkTest do
  @moduledoc """
  B-5157: Alpine's php84 package installs only `usr/bin/php84`; the `php`
  command comes from php83. Laravel guests run `php artisan ...`, so the
  assembled image needs `usr/bin/php -> php84`.
  """
  use ExUnit.Case, async: true

  alias Fusebox.Image

  defp mount(files) do
    root = Path.join(System.tmp_dir!(), "php-link-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "usr/bin"))

    Enum.each(files, fn {rel, content} -> File.write!(Path.join(root, rel), content) end)
    on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  test "links usr/bin/php to php84 when only php84 is installed" do
    root = mount([{"usr/bin/php84", "84"}])

    assert :ok = Image.link_php(root)
    link = Path.join(root, "usr/bin/php")
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
    # Relative, so it resolves inside the guest, not on the host.
    assert File.read_link!(link) == "php84"
  end

  test "leaves an existing php alone" do
    root = mount([{"usr/bin/php84", "84"}, {"usr/bin/php", "83"}])

    assert :ok = Image.link_php(root)
    assert File.read!(Path.join(root, "usr/bin/php")) == "83"
  end

  test "does nothing without php84" do
    root = mount([])

    assert :ok = Image.link_php(root)
    assert {:error, :enoent} = File.lstat(Path.join(root, "usr/bin/php"))
  end

  test "does nothing when usr/bin is a symlink" do
    root = Path.join(System.tmp_dir!(), "php-link-#{System.unique_integer([:positive])}")
    elsewhere = Path.join(root, "elsewhere")
    File.mkdir_p!(elsewhere)
    File.write!(Path.join(elsewhere, "php84"), "84")
    File.mkdir_p!(Path.join(root, "usr"))
    File.ln_s!(elsewhere, Path.join(root, "usr/bin"))
    on_exit(fn -> File.rm_rf!(root) end)

    assert :ok = Image.link_php(root)
    assert {:error, :enoent} = File.lstat(Path.join(elsewhere, "php"))
  end
end
