defmodule Fusebox.SafeTar do
  @moduledoc """
  Unpacks a release tarball, which is tenant data, into a scratch directory
  (B-5165).

  This replaces `:erl_tar.extract/2`. erl_tar checks a symlink's target
  relative to the extract root rather than to the link's own directory, so
  it refuses every target with `..`, including Laravel's
  `public/media -> ../storage/app/public/media`, which stays inside the tree.

  The tarball is streamed through zlib (gzip or plain tar) and its headers
  are read here: ustar, GNU long names (`L`/`K`) and pax (`x`) `path`,
  `linkpath` and `size`. Each member is checked before anything is written
  for it.

    * **Member paths** must be relative. `.` and empty parts are dropped, and
      a path with `..` is refused (`:unsafe_path`).
    * **Symlinks** must point inside the tree when resolved from the link's
      own directory. A target is refused if it is absolute, climbs above the
      root, or passes through another symlink of the archive before its last
      part (the kernel resolves that link first, which a check on the text
      cannot follow). A link's own parent may not be a symlink either.
      Refused: `{"<link> -> <target>", :unsafe_symlink}`.
    * **Hardlinks** must name a regular file already unpacked inside the
      tree (`:unsafe_hardlink`).
    * **Devices, FIFOs and sparse, volume or unknown members** are refused
      (`:unsupported_member`).
    * **Symlinks are created last**, after every other member, so no member
      is ever written through a link from the same archive. A link whose path
      is already taken fails with `:eexist`.
    * **Modes** are masked to `0o777` (no setuid, setgid or sticky). Owners
      and mtimes are not restored.
    * **Header data** (`L`, `K`, `x`, `g`) is read into memory, so it is
      capped at 1 MiB; a larger declared size is refused before any of it is
      read (`:header_too_large`, B-5171).
    * **Malformed archive bytes** never raise: a bad header, pax record or
      size gives `:bad_header`, corrupt gzip `:bad_gzip`.

  Errors come back as `{:error, {member, reason}}`.
  """

  import Bitwise

  @block 512
  @chunk 65_536
  @zero_block :binary.copy(<<0>>, @block)
  # B-5171: L/K/x/g data is read whole; pax records and long names are a few
  # hundred bytes in practice.
  @max_header_data 1_048_576

  @type reason ::
          :unsafe_path
          | :unsafe_symlink
          | :unsafe_hardlink
          | :unsupported_member
          | :bad_header
          | :bad_gzip
          | :header_too_large
          | :truncated
          | :eexist
          | atom()

  @doc "Unpacks `tarball` into `dest` (created if missing)."
  @spec extract(Path.t(), Path.t()) :: :ok | {:error, {String.t(), reason()}}
  def extract(tarball, dest) do
    start = System.monotonic_time(:microsecond)
    result = do_extract(tarball, dest)

    :telemetry.execute(
      [:fusebox, :safe_tar, :extract],
      %{duration: System.monotonic_time(:microsecond) - start},
      %{result: if(result == :ok, do: :ok, else: :error)}
    )

    result
  end

  defp do_extract(tarball, dest) do
    File.mkdir_p!(dest)

    with {:ok, io} <- File.open(tarball, [:read, :binary, :raw]),
         {:ok, reader} <- open_reader_or_close(io) do
      extract_entries(io, reader, dest)
    else
      {:error, {_member, _reason}} = err -> err
      {:error, reason} -> {:error, {Path.basename(tarball), reason}}
    end
  end

  defp open_reader_or_close(io) do
    {:ok, open_reader(io)}
  catch
    {:safe_tar, member, reason} ->
      File.close(io)
      {:error, {member, reason}}
  end

  defp extract_entries(io, reader, dest) do
    state = %{dest: dest, files: MapSet.new(), dirs: [], links: []}
    state = read_entries(reader, state, %{})

    # Directory modes after the files (a 0555 directory would refuse
    # its own children), links after everything.
    Enum.each(state.dirs, fn {path, mode} -> File.chmod(path, mode) end)
    create_symlinks(Enum.reverse(state.links), state.dest)
    :ok
  catch
    {:safe_tar, member, reason} -> {:error, {member, reason}}
  after
    close_reader(reader)
    File.close(io)
  end

  # ── Stream reader ────────────────────────────────────────────────────

  defp open_reader(io) do
    first = read_chunk(io)

    case first do
      <<0x1F, 0x8B, _::binary>> ->
        z = :zlib.open()
        :ok = :zlib.inflateInit(z, 31)

        try do
          {io, z, inflate(z, first), false}
        catch
          {:safe_tar, _, _} = thrown ->
            :zlib.close(z)
            throw(thrown)
        end

      _ ->
        {io, nil, first, first == ""}
    end
  end

  defp close_reader({_io, nil, _, _}), do: :ok

  defp close_reader({_io, z, _, _}) do
    :zlib.close(z)
  catch
    _, _ -> :ok
  end

  defp read_chunk(io) do
    case IO.binread(io, @chunk) do
      data when is_binary(data) -> data
      :eof -> ""
      {:error, reason} -> throw({:safe_tar, "", reason})
    end
  end

  # Corrupt gzip makes zlib raise (:data_error); that is archive bytes, so an
  # error, not a crash (B-5171).
  defp inflate(z, data) do
    z |> :zlib.inflate(data) |> IO.iodata_to_binary()
  rescue
    ErlangError -> throw({:safe_tar, "", :bad_gzip})
  end

  defp take({_io, _z, buf, _eof} = r, n) when byte_size(buf) >= n do
    <<out::binary-size(n), rest::binary>> = buf
    {out, put_elem(r, 2, rest)}
  end

  defp take({_io, _z, _buf, true}, _n), do: throw({:safe_tar, "", :truncated})

  defp take({io, z, buf, false}, n) do
    case read_chunk(io) do
      "" -> take({io, z, buf, true}, n)
      data -> take({io, z, buf <> if(z, do: inflate(z, data), else: data), false}, n)
    end
  end

  # Refills an empty buffer; `{true, r}` once the archive has no more bytes.
  defp at_eof?({_io, _z, "", true} = r), do: {true, r}

  defp at_eof?({io, z, "", false}) do
    case read_chunk(io) do
      "" -> {true, {io, z, "", true}}
      data -> at_eof?({io, z, if(z, do: inflate(z, data), else: data), false})
    end
  end

  defp at_eof?(r), do: {false, r}

  # Reads `size` bytes of member data plus the padding to the next block.
  defp read_data(r, size) do
    {data, r} = take(r, size)
    {data, skip_padding(r, size)}
  end

  defp skip_padding(r, size) do
    case rem(size, @block) do
      0 -> r
      n -> r |> take(@block - n) |> elem(1)
    end
  end

  defp copy_data(r, _fd, 0), do: r

  defp copy_data(r, fd, left) do
    {data, r} = take(r, min(left, @chunk))
    :ok = IO.binwrite(fd, data)
    copy_data(r, fd, left - byte_size(data))
  end

  # ── Headers ──────────────────────────────────────────────────────────

  defp read_entries(r, state, pending) do
    case at_eof?(r) do
      {true, _r} ->
        state

      {false, r} ->
        case take(r, @block) do
          {@zero_block, _r} ->
            state

          {header, r} ->
            {entry, r} = parse_header(header, r)
            handle(entry, r, state, pending)
        end
    end
  end

  defp parse_header(header, r) do
    <<name::binary-size(100), mode::binary-size(8), _uid::binary-size(8), _gid::binary-size(8),
      size::binary-size(12), _mtime::binary-size(12), chksum::binary-size(8),
      type::binary-size(1), link::binary-size(100), magic::binary-size(6),
      _version::binary-size(2), _uname::binary-size(32), _gname::binary-size(32),
      _major::binary-size(8), _minor::binary-size(8), prefix::binary-size(155),
      _pad::binary-size(12)>> = header

    name = cstr(name)
    unless checksum_ok?(header, chksum), do: throw({:safe_tar, name, :bad_header})

    name =
      case {String.starts_with?(magic, "ustar"), cstr(prefix)} do
        {true, p} when p != "" -> p <> "/" <> name
        _ -> name
      end

    entry = %{
      name: name,
      mode: parse_num(mode, name),
      size: parse_num(size, name),
      type: type,
      link: cstr(link)
    }

    {entry, r}
  end

  defp checksum_ok?(header, chksum) do
    <<pre::binary-size(148), _::binary-size(8), post::binary>> = header
    blanked = pre <> "        " <> post
    unsigned = blanked |> :binary.bin_to_list() |> Enum.sum()
    signed = for(<<b::signed-8 <- blanked>>, do: b) |> Enum.sum()

    case parse_octal(chksum) do
      {:ok, v} -> v == unsigned or v == signed
      :error -> false
    end
  end

  defp cstr(bin) do
    case :binary.split(bin, <<0>>) do
      [s | _] -> s
    end
  end

  defp parse_num(<<b, rest::binary>>, _name) when (b &&& 0x80) != 0,
    do: :binary.decode_unsigned(<<b &&& 0x7F>> <> rest)

  defp parse_num(bin, name) do
    case parse_octal(bin) do
      {:ok, v} -> v
      :error -> throw({:safe_tar, name, :bad_header})
    end
  end

  defp parse_octal(bin) do
    case bin |> cstr() |> String.trim() do
      "" ->
        {:ok, 0}

      s ->
        case Integer.parse(s, 8) do
          {v, ""} -> {:ok, v}
          _ -> :error
        end
    end
  end

  # A pax record is "<len> <key>=<value>\n", <len> counting the whole record.
  # Anything else, and a `size` that is not a non-negative decimal, is a bad
  # header, never a raise (B-5171).
  defp parse_pax(data, acc \\ %{})
  defp parse_pax("", acc), do: acc

  defp parse_pax(data, acc) do
    with {len, " " <> _} when len > 0 and len <= byte_size(data) <- Integer.parse(data),
         <<record::binary-size(len), rest::binary>> <- data,
         true <- String.ends_with?(record, "\n"),
         [_len, kv] <- :binary.split(record, " "),
         [key, value] <- :binary.split(binary_part(kv, 0, byte_size(kv) - 1), "="),
         {:ok, acc} <- pax_field(key, value, acc) do
      parse_pax(rest, acc)
    else
      _ -> throw({:safe_tar, "pax header", :bad_header})
    end
  end

  defp pax_field("path", value, acc), do: {:ok, Map.put(acc, :name, value)}
  defp pax_field("linkpath", value, acc), do: {:ok, Map.put(acc, :link, value)}

  defp pax_field("size", value, acc) do
    case Integer.parse(value) do
      {size, ""} when size >= 0 -> {:ok, Map.put(acc, :size, size)}
      _ -> :error
    end
  end

  defp pax_field(_key, _value, acc), do: {:ok, acc}

  # ── Members ──────────────────────────────────────────────────────────

  # B-5171: header data is read whole, so its size is checked first.
  defp handle(%{type: type, size: size, name: name}, _r, _state, _pending)
       when type in ["L", "K", "x", "g"] and size > @max_header_data,
       do: throw({:safe_tar, name, :header_too_large})

  # GNU long name / long link: the data is the name for the next member.
  defp handle(%{type: "L", size: size}, r, state, pending) do
    {data, r} = read_data(r, size)
    read_entries(r, state, Map.put(pending, :name, cstr(data)))
  end

  defp handle(%{type: "K", size: size}, r, state, pending) do
    {data, r} = read_data(r, size)
    read_entries(r, state, Map.put(pending, :link, cstr(data)))
  end

  defp handle(%{type: "x", size: size}, r, state, pending) do
    {data, r} = read_data(r, size)
    read_entries(r, state, Map.merge(pending, parse_pax(data)))
  end

  defp handle(%{type: "g", size: size}, r, state, pending) do
    {_data, r} = read_data(r, size)
    read_entries(r, state, pending)
  end

  defp handle(entry, r, state, pending) do
    entry = Map.merge(entry, pending)
    {state, r} = member(entry, r, state)
    read_entries(r, state, %{})
  end

  defp member(%{type: type} = e, r, state) when type in ["0", <<0>>, "7"] do
    parts = member_path!(e.name)
    path = target_path(state.dest, parts)
    mkdir_parent!(path, e.name)

    r =
      case File.open(path, [:write, :binary, :raw]) do
        {:ok, fd} ->
          try do
            copy_data(r, fd, e.size)
          after
            File.close(fd)
          end

        {:error, reason} ->
          throw({:safe_tar, e.name, reason})
      end

    File.chmod!(path, e.mode &&& 0o777)
    r = skip_padding(r, e.size)
    {%{state | files: MapSet.put(state.files, Path.join(parts))}, r}
  end

  defp member(%{type: "5"} = e, r, state) do
    r = skip_member_data(r, e.size)

    case member_path(e.name) do
      {:ok, []} ->
        {state, r}

      {:ok, parts} ->
        path = target_path(state.dest, parts)

        case File.mkdir_p(path) do
          :ok -> {%{state | dirs: [{path, e.mode &&& 0o777} | state.dirs]}, r}
          {:error, reason} -> throw({:safe_tar, e.name, reason})
        end

      :error ->
        throw({:safe_tar, e.name, :unsafe_path})
    end
  end

  defp member(%{type: "1"} = e, r, state) do
    parts = member_path!(e.name)
    r = skip_member_data(r, e.size)
    label = "#{e.name} -> #{e.link}"

    target_parts =
      case member_path(e.link) do
        {:ok, [_ | _] = tp} -> tp
        _ -> throw({:safe_tar, label, :unsafe_hardlink})
      end

    unless MapSet.member?(state.files, Path.join(target_parts)),
      do: throw({:safe_tar, label, :unsafe_hardlink})

    path = target_path(state.dest, parts)
    mkdir_parent!(path, e.name)

    case File.ln(target_path(state.dest, target_parts), path) do
      :ok -> {%{state | files: MapSet.put(state.files, Path.join(parts))}, r}
      {:error, reason} -> throw({:safe_tar, e.name, reason})
    end
  end

  defp member(%{type: "2"} = e, r, state) do
    parts = member_path!(e.name)
    r = skip_member_data(r, e.size)
    {%{state | links: [{parts, e.name, e.link} | state.links]}, r}
  end

  defp member(e, _r, _state), do: throw({:safe_tar, e.name, :unsupported_member})

  defp skip_member_data(r, 0), do: r
  defp skip_member_data(r, size), do: r |> read_data(size) |> elem(1)

  defp member_path!(name) do
    case member_path(name) do
      {:ok, [_ | _] = parts} -> parts
      _ -> throw({:safe_tar, name, :unsafe_path})
    end
  end

  # Relative parts of a member path, `.` and empty parts dropped. Absolute
  # paths and any `..` are refused.
  defp member_path("/" <> _), do: :error

  defp member_path(name) do
    parts = name |> String.split("/") |> Enum.reject(&(&1 in ["", "."]))
    if ".." in parts, do: :error, else: {:ok, parts}
  end

  defp target_path(dest, parts), do: Path.join([dest | parts])

  defp mkdir_parent!(path, name) do
    case File.mkdir_p(Path.dirname(path)) do
      :ok -> :ok
      {:error, reason} -> throw({:safe_tar, name, reason})
    end
  end

  # ── Symlinks ─────────────────────────────────────────────────────────

  defp create_symlinks(links, dest) do
    link_set = MapSet.new(links, fn {parts, _, _} -> parts end)

    Enum.each(links, fn {parts, name, target} ->
      label = "#{name} -> #{target}"

      unless safe_symlink?(parts, target, link_set),
        do: throw({:safe_tar, label, :unsafe_symlink})

      path = target_path(dest, parts)
      mkdir_parent!(path, name)

      case File.ln_s(target, path) do
        :ok -> :ok
        {:error, reason} -> throw({:safe_tar, name, reason})
      end
    end)
  end

  @doc false
  # The link sits at `parts`; its target is resolved from its directory.
  def safe_symlink?(parts, target, link_set) do
    dir = Enum.drop(parts, -1)

    cond do
      target == "" or String.starts_with?(target, "/") -> false
      String.contains?(target, <<0>>) -> false
      through_link?(dir, link_set) -> false
      true -> resolve(dir, String.split(target, "/"), link_set)
    end
  end

  # True if a directory on the way (a proper prefix ending in `dir`) is a
  # symlink of the archive.
  defp through_link?(dir, link_set) do
    dir
    |> Enum.scan([], fn part, acc -> acc ++ [part] end)
    |> Enum.any?(&MapSet.member?(link_set, &1))
  end

  defp resolve(_cur, [], _link_set), do: true
  defp resolve(cur, [p | rest], link_set) when p in ["", "."], do: resolve(cur, rest, link_set)
  defp resolve([], [".." | _], _link_set), do: false
  defp resolve(cur, [".." | rest], link_set), do: resolve(Enum.drop(cur, -1), rest, link_set)

  defp resolve(cur, [p | rest], link_set) do
    next = cur ++ [p]

    # A link in the middle of the target is resolved by the kernel first;
    # only the last part may be one (it is checked on its own).
    if rest != [] and Enum.any?(rest, &(&1 not in ["", "."])) and MapSet.member?(link_set, next),
      do: false,
      else: resolve(next, rest, link_set)
  end
end
