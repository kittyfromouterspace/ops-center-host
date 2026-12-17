defmodule Fusebox.MeiliQuiesceConfigTest do
  @moduledoc """
  The index-writer quiesce/resume around a search snapshot is project-specific:
  which VM and which in-guest command come from configuration (or opts), with
  no built-in default.
  """
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane

  setup do
    prev = Application.get_env(:fusebox, :meili_snapshot_source)
    Application.delete_env(:fusebox, :meili_snapshot_source)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:fusebox, :meili_snapshot_source, prev),
        else: Application.delete_env(:fusebox, :meili_snapshot_source)
    end)
  end

  test "quiesce is refused when nothing is configured" do
    assert {:error, :meili_quiesce_not_configured} = ControlPlane.meili_quiesce_build([])
  end

  test "resume is refused when nothing is configured" do
    assert {:error, :meili_quiesce_not_configured} = ControlPlane.meili_resume_build([])
  end

  test "settings come from config, opts override" do
    Application.put_env(:fusebox, :meili_snapshot_source,
      slug: "search_build",
      quiesce_command: "/opt/app/bin/quiesce",
      resume_command: "/opt/app/bin/resume"
    )

    assert %{
             slug: "search_build",
             quiesce_command: "/opt/app/bin/quiesce",
             resume_command: "/opt/app/bin/resume"
           } =
             ControlPlane.meili_source_settings([])

    assert %{slug: "other"} = ControlPlane.meili_source_settings(slug: "other")
  end

  test "an invalid slug is refused" do
    assert {:error, {:invalid, :slug, _}} =
             ControlPlane.meili_quiesce_build(
               slug: "../x",
               quiesce_command: "true",
               resume_command: "true"
             )
  end
end
