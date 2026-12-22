defmodule Fusebox.ImagePhpLinkTest do
  @moduledoc """
  B-5157/B-5158: Alpine's phpNN packages install only `usr/bin/phpNN`; the `php`
  command comes from php83. Laravel guests run `php artisan ...`, so the
  assembled image needs `usr/bin/php -> php84`.
  """
  use ExUnit.Case, async: true

  alias Fusebox.Image

  defp mount(files) do
    root = Path.join(System.tmp_dir!(), "php-link-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "usr/bin"))

    File.mkdir_p!(Path.join(root, "usr/sbin"))

    Enum.each(files, fn {rel, content} ->
      File.mkdir_p!(Path.dirname(Path.join(root, rel)))
      File.write!(Path.join(root, rel), content)
    end)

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

  # B-5158: the guest gets the project's pinned PHP (php82/83/84).
  test "links the installed version's php and php-fpm, whichever it is" do
    root = mount([{"usr/bin/php82", "82"}, {"usr/sbin/php-fpm82", "fpm82"}])

    assert :ok = Image.link_php(root)
    assert File.read_link!(Path.join(root, "usr/bin/php")) == "php82"
    assert File.read_link!(Path.join(root, "usr/sbin/php-fpm")) == "php-fpm82"
  end

  test "php84 with fpm gets both links" do
    root = mount([{"usr/bin/php84", "84"}, {"usr/sbin/php-fpm84", "fpm84"}])

    assert :ok = Image.link_php(root)
    assert File.read_link!(Path.join(root, "usr/bin/php")) == "php84"
    assert File.read_link!(Path.join(root, "usr/sbin/php-fpm")) == "php-fpm84"
  end

  test "php83 keeps its own php; php-fpm is still linked" do
    root = mount([{"usr/bin/php83", "83"}, {"usr/bin/php", "own"}, {"usr/sbin/php-fpm83", "f"}])

    assert :ok = Image.link_php(root)
    assert File.read!(Path.join(root, "usr/bin/php")) == "own"
    assert File.read_link!(Path.join(root, "usr/sbin/php-fpm")) == "php-fpm83"
  end

  test "an existing php-fpm is kept" do
    root =
      mount([{"usr/bin/php84", "84"}, {"usr/sbin/php-fpm84", "f"}, {"usr/sbin/php-fpm", "own"}])

    assert :ok = Image.link_php(root)
    assert File.read!(Path.join(root, "usr/sbin/php-fpm")) == "own"
  end

  test "with several versions the highest is linked" do
    root = mount([{"usr/bin/php83", "83"}, {"usr/bin/php84", "84"}])

    assert :ok = Image.link_php(root)
    assert File.read_link!(Path.join(root, "usr/bin/php")) == "php84"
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
