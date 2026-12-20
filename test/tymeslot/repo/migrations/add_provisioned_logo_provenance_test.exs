defmodule Tymeslot.Repo.Migrations.AddProvisionedLogoProvenanceTest do
  use Tymeslot.DataCase, async: false

  alias Tymeslot.Test.{MediaFixtures, MigrationRunner, UploadRoot}
  alias Tymeslot.ThemeCustomizations
  alias Tymeslot.ThemeCustomizations.Assets
  alias Tymeslot.ThemeCustomizations.ThemeCustomizationQueries, as: Queries

  @moduletag :themes
  @moduletag :migrations
  @moduletag sync: [:migrations, :file_system]

  @version 20_261_220_130_418
  @paper "3"

  setup do
    UploadRoot.isolate("provisioned_logo_migration")
    %{profile: insert(:profile), png: MediaFixtures.png()}
  end

  @tag :tmp_dir
  test "an existing dashboard logo has no provenance until a managed upload", ctx do
    dashboard = dashboard_logo(ctx, ctx.png)
    old_path = dashboard.settings["logo_path"]
    old_bytes = File.read!(UploadRoot.path(old_path))

    MigrationRunner.rerun!(@version)

    upgraded = Queries.get_by_profile_and_theme(ctx.profile.id, @paper)
    assert upgraded.id == dashboard.id
    assert upgraded.settings == dashboard.settings
    assert upgraded.logo_source_sha256 == nil
    assert upgraded.installed_logo_path == nil
    assert File.read!(UploadRoot.path(old_path)) == old_bytes

    source = stored_logo(ctx, ctx.png)
    assert {:ok, {:ok, provisioned}} = provision(ctx.profile, source)
    assert provisioned.id == dashboard.id
    assert provisioned.settings["logo_path"] == source.path
    assert provisioned.installed_logo_path == source.path
    assert provisioned.logo_source_sha256 == source.sha256
  end

  @tag :tmp_dir
  test "dashboard settings edits preserve provenance, while replacement and removal clear it",
       ctx do
    source = stored_logo(ctx, ctx.png)
    assert {:ok, {:ok, _provisioned}} = provision(ctx.profile, source)

    assert {:ok, changed} =
             ThemeCustomizations.upsert_theme_customization(ctx.profile.id, @paper, %{
               "font" => "plex"
             })

    assert changed.settings["font"] == "plex"
    assert changed.installed_logo_path == source.path
    assert changed.logo_source_sha256 == source.sha256

    replaced = dashboard_logo(ctx, ctx.png)
    refute replaced.settings["logo_path"] == source.path
    assert replaced.installed_logo_path == nil
    assert replaced.logo_source_sha256 == nil

    assert {:ok, {:ok, _provisioned_again}} = provision(ctx.profile, stored_logo(ctx, ctx.png))

    assert {:ok, removed} =
             ThemeCustomizations.apply_option(ctx.profile.id, @paper, :logo, %{
               "field" => "logo_path",
               "value" => ""
             })

    assert removed.settings["logo_path"] == nil
    assert removed.installed_logo_path == nil
    assert removed.logo_source_sha256 == nil
  end

  test "a first-write race does not replace the winning dashboard row", ctx do
    assert {:ok, row} =
             ThemeCustomizations.upsert_theme_customization(ctx.profile.id, @paper, %{
               "font" => "plex"
             })

    source = stored_logo(ctx, ctx.png)

    assert {:ok, {:error, :concurrent_change}} =
             Repo.transaction(fn ->
               Queries.write_provisioned_logo(nil, ctx.profile.id, @paper, %{}, source)
             end)

    assert Queries.get_by_profile_and_theme(ctx.profile.id, @paper) == row
  end

  test "provenance cannot point to an image belonging to another profile", ctx do
    other = %{ctx | profile: insert(:profile)}
    source = stored_logo(other, ctx.png)

    assert {:ok, {:error, changeset}} = provision(ctx.profile, source)
    refute changeset.valid?
    assert Queries.get_by_profile_and_theme(ctx.profile.id, @paper) == nil
  end

  defp dashboard_logo(ctx, bytes) do
    path = Path.join(ctx.tmp_dir, "logo.png")
    File.write!(path, bytes)

    assert {:ok, row} =
             ThemeCustomizations.attach_asset(ctx.profile.id, @paper, :logo_path, %{
               path: path,
               filename: "logo.png"
             })

    row
  end

  defp stored_logo(ctx, bytes) do
    assert {:ok, stored_path} =
             Assets.prepare_logo(ctx.profile.id, @paper, bytes)

    %{path: stored_path, sha256: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)}
  end

  defp provision(profile, source) do
    Repo.transaction(fn ->
      locked = Queries.lock_by_profile_and_theme(profile.id, @paper)
      Queries.write_provisioned_logo(locked, profile.id, @paper, %{}, source)
    end)
  end
end
