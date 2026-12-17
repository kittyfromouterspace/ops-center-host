defmodule Fusebox.TmpDir do
  @moduledoc """
  Private scratch directories under the system tmp dir.

  The name carries a fixed prefix (sudoers rules and the cleanup sweep match
  on it) plus 128 random bits, and the directory is created with an
  exclusive `mkdir` and mode 0700 — another local user can neither predict
  the path nor pre-create it.
  """

  @spec make!(String.t()) :: Path.t()
  def make!(prefix) when is_binary(prefix) do
    unless prefix =~ ~r/\A[A-Za-z0-9._-]+\z/ do
      raise ArgumentError, "invalid tmp dir prefix: #{inspect(prefix)}"
    end

    attempt(prefix, 5)
  end

  defp attempt(prefix, 0),
    do: raise(File.Error, reason: :eexist, action: "make tmp dir", path: prefix)

  defp attempt(prefix, n) do
    name = prefix <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    path = Path.join(System.tmp_dir!(), name)

    case File.mkdir(path) do
      :ok ->
        File.chmod!(path, 0o700)
        path

      {:error, :eexist} ->
        attempt(prefix, n - 1)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "make tmp dir", path: path
    end
  end
end
