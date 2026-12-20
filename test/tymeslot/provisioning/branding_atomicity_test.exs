defmodule Tymeslot.Provisioning.BrandingAtomicityTest do
  use Tymeslot.DataCase, async: false

  alias Tymeslot.Profiles
  alias Tymeslot.Provisioning.{Branding, BrandingLifecycle, ClaimQueries}
  alias Tymeslot.Test.{MediaFixtures, UploadRoot}
  alias Tymeslot.ThemeCustomizations
  alias Tymeslot.ThemeCustomizations.{Assets, ThemeCustomizationQueries}

  @moduletag :themes
  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag sync: [:app_env, :file_system]

  @project "branding"
  @paper "3"

  setup %{tmp_dir: directory} do
    File.chmod!(directory, 0o700)
    root = UploadRoot.isolate("provisioned_brand_atomicity")
    File.mkdir_p!(root)
    manifest = Path.join(directory, "manifest.json")
    profile = insert(:profile, booking_theme: "1")
    assert {:ok, _claim} = ClaimQueries.insert(@project, profile.user.email, profile.user_id)

    {:ok, old} =
      Assets.attach_asset(profile.id, @paper, :logo_path, %{
        path: MediaFixtures.temp_copy!("gps.png")
      })

    data = MediaFixtures.read!("gps_portrait.jpg")
    File.write!(Path.join(directory, "replacement.jpg"), data)

    brand =
      Branding.effective(
        %{
          "theme" => %{"name" => "paper", "settings" => %{"colour_mode" => "dark"}},
          "logo" => %{"file" => "replacement.jpg", "sha256" => digest(data)}
        },
        nil,
        profile
      )

    assert {:ok, plan} = Branding.prepare(brand, profile)
    %{root: root, manifest: manifest, profile: profile, old: old, plan: plan, data: data}
  end

  test "a refused theme switch rolls back the new logo and removes only its file", context do
    # The constraint fires on the final profile write, after the logo row
    # was written. It is local to this sandbox transaction.
    Repo.query!("ALTER TABLE profiles ADD CHECK (booking_theme <> '3') NOT VALID")

    assert {:failed, :dependency_failed} = apply_brand(context)
    assert Repo.reload!(context.profile).booking_theme == "1"
    assert ThemeCustomizations.get_by_profile_and_theme(context.profile.id, @paper) == context.old
    assert files(context.root) == [context.old.settings["logo_path"]]
  end

  test "a newer dashboard setting refuses the stale upload and keeps its working file", context do
    {:ok, current} =
      ThemeCustomizations.upsert_theme_customization(context.profile.id, @paper, %{
        "colour_mode" => "light"
      })

    assert {:failed, :concurrent_change} = apply_brand(context)
    assert Repo.reload!(context.profile).booking_theme == "1"
    assert ThemeCustomizations.get_by_profile_and_theme(context.profile.id, @paper) == current
    assert files(context.root) == [context.old.settings["logo_path"]]
  end

  test "a failure to store a new asset or reread staged bytes preserves native settings",
       context do
    old_path = context.old.settings["logo_path"]
    relative_directory = Path.dirname(old_path)
    File.rename!(Path.join(context.root, relative_directory), Path.join(context.root, "saved"))
    File.write!(Path.join(context.root, relative_directory), "blocked destination")

    assert {:failed, :dependency_failed} = apply_brand(context)
    assert ThemeCustomizations.get_by_profile_and_theme(context.profile.id, @paper) == context.old
    assert File.regular?(Path.join([context.root, "saved", Path.basename(old_path)]))
    assert Repo.reload!(context.profile).booking_theme == "1"

    File.write!(
      Path.join(Path.dirname(context.manifest), "replacement.jpg"),
      "replaced staged data"
    )

    assert {:failed, :invalid_logo} = apply_brand(context)
    assert ThemeCustomizations.get_by_profile_and_theme(context.profile.id, @paper) == context.old
  end

  test "an uncertain commit preserves both files until the installed path is confirmed",
       context do
    profile = context.profile
    scope = %{profile_id: profile.id, theme_id: @paper}
    assert {:ok, candidate} = Assets.prepare_logo(profile.id, @paper, context.data)
    upload = %{sha256: digest(context.data), path: candidate}

    assert {:failed, :outcome_unknown} =
             BrandingLifecycle.settle({:error, :outcome_unknown}, context.plan, scope, upload)

    assert Enum.sort(files(context.root)) ==
             Enum.sort([context.old.settings["logo_path"], candidate])

    # The database may have made this row durable before the client lost the
    # commit acknowledgement. Resolve ownership from the installed path.
    assert {:ok, {_row, _profile}} =
             Repo.transaction(fn ->
               row = ThemeCustomizationQueries.lock_by_profile_and_theme(profile.id, @paper)

               assert {:ok, saved} =
                        ThemeCustomizationQueries.write_provisioned_logo(
                          row,
                          profile.id,
                          @paper,
                          %{},
                          upload
                        )

               assert {:ok, selected} = Profiles.update_booking_theme(profile, @paper)
               {saved, selected}
             end)

    assert BrandingLifecycle.settle({:error, :outcome_unknown}, context.plan, scope, upload) ==
             :updated

    assert files(context.root) == [candidate]

    assert ThemeCustomizations.get_by_profile_and_theme(profile.id, @paper).settings["logo_path"] ==
             candidate
  end

  defp apply_brand(%{profile: profile, plan: plan, manifest: manifest}) do
    BrandingLifecycle.reconcile(
      @project,
      profile.user.email,
      profile.user_id,
      plan,
      manifest,
      :apply
    )
  end

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp files(root) do
    root
    |> Path.join("**/*")
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
  end
end
