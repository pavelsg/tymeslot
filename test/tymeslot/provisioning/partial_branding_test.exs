defmodule Tymeslot.Provisioning.PartialBrandingTest do
  @moduledoc "Exercises partial project branding against the native profile theme settings."

  use Tymeslot.DataCase, async: true

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.Report
  alias Tymeslot.ThemeCustomizations

  @moduletag :themes
  @moduletag :integration
  @moduletag :tmp_dir

  @project "studio"
  @owner "owner@example.com"
  @second "second@example.com"
  @quill "1"
  @rhythm "2"

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{path: Path.join(dir, "project.json")}
  end

  test "a named project theme uses the existing background kind and preserves omitted settings",
       %{path: path} do
    profile = insert(:profile, user: insert(:user, email: @owner), booking_theme: @quill)
    background = %{"background_type" => "color", "background_value" => "#abcdef"}
    seed_settings(profile, @quill, Map.put(background, "color_scheme", "forest"))
    project = quill(%{"background_value" => "#123456"})
    stage(path, %{@owner => %{}}, project)

    assert {:ok, %Report{ok: true, changed: true} = check} =
             no_writes(fn -> reconcile(path, true) end)

    assert resource(check, @owner) == :would_update
    assert settings(profile, @quill)["background_value"] == "#abcdef"

    assert {:ok, %Report{ok: true, changed: true} = apply} = reconcile(path, false)
    assert resource(apply, @owner) == :updated

    assert %{
             "background_type" => "color",
             "background_value" => "#123456",
             "color_scheme" => "forest"
           } = settings(profile, @quill)

    for check? <- [true, false] do
      assert {:ok, %Report{ok: true, changed: false} = repeated} =
               no_writes(fn -> reconcile(path, check?) end)

      assert resource(repeated, @owner) == :unchanged
    end
  end

  test "new profiles use the declared theme's native defaults for omitted values",
       %{path: path} do
    accounts = %{
      @owner => %{"account" => %{"password_hash" => build(:user).password_hash}}
    }

    stage(path, accounts, quill(%{"background_value" => "#123456"}))
    assert_invalid_project(path)

    stage(path, accounts, quill(%{"background_value" => "gradient_2"}))

    assert {:ok, %Report{ok: true, changed: true} = check} =
             no_writes(fn -> reconcile(path, true) end)

    assert resource(check, @owner) == :would_create
    assert {:ok, %Report{ok: true, changed: true}} = reconcile(path, false)
    profile = Profiles.get_profile(Repo.get_by!(UserSchema, email: @owner).id)

    assert %{"background_type" => "gradient", "background_value" => "gradient_2"} =
             settings(profile, @quill)

    for check? <- [true, false] do
      assert {:ok, %Report{ok: true, changed: false} = repeated} =
               no_writes(fn -> reconcile(path, check?) end)

      assert resource(repeated, @owner) == :unchanged
    end
  end

  test "switching themes uses the saved destination settings or its defaults, whichever exists",
       %{path: path} do
    profile = insert(:profile, user: insert(:user, email: @owner), booking_theme: @rhythm)
    color = %{"background_type" => "color", "background_value" => "#abcdef"}
    source = seed_settings(profile, @rhythm, color)

    stage(path, %{@owner => %{}}, quill(%{"background_value" => "#123456"}))
    assert_invalid_project(path)
    assert Repo.reload!(profile).booking_theme == @rhythm

    seed_settings(profile, @quill, Map.put(color, "background_value", "#654321"))

    assert {:ok, %Report{ok: true, changed: true}} = no_writes(fn -> reconcile(path, true) end)
    assert {:ok, %Report{ok: true, changed: true}} = reconcile(path, false)
    assert Repo.reload!(profile).booking_theme == @quill

    assert %{"background_type" => "color", "background_value" => "#123456"} =
             settings(profile, @quill)

    assert ThemeCustomizations.get_by_profile_and_theme(profile.id, @rhythm) == source
    assert {:ok, %Report{ok: true, changed: false}} = no_writes(fn -> reconcile(path, false) end)
  end

  test "account overrides cannot hide project values invalid for any account's saved context",
       %{path: path} do
    first = insert(:profile, user: insert(:user, email: @owner), booking_theme: @quill)

    seeded =
      seed_settings(first, @quill, %{
        "background_type" => "color",
        "background_value" => "#abcdef"
      })

    second = insert(:profile, user: insert(:user, email: @second), booking_theme: @quill)
    color_override = quill(%{"background_type" => "color", "background_value" => "#654321"})
    switch_override = %{"theme" => %{"name" => "paper", "settings" => %{"font" => "inter"}}}
    project = quill(%{"background_value" => "#123456"})

    for override <- [color_override, switch_override] do
      accounts = %{
        @owner => %{"branding" => color_override},
        @second => %{"branding" => override}
      }

      stage(path, accounts, project)
      assert_invalid_project(path)
      assert ThemeCustomizations.get_by_profile_and_theme(first.id, @quill) == seeded
      assert ThemeCustomizations.get_by_profile_and_theme(second.id, @quill) == nil
    end

    # Valid overrides take precedence once the project value is valid by itself.
    stage(path, %{@owner => %{"branding" => color_override}}, project)
    assert {:ok, %Report{ok: true, changed: true}} = no_writes(fn -> reconcile(path, true) end)
    assert {:ok, %Report{ok: true, changed: true}} = reconcile(path, false)
    assert settings(first, @quill)["background_value"] == "#654321"
    assert {:ok, %Report{ok: true, changed: false}} = no_writes(fn -> reconcile(path, false) end)
  end

  test "a partial custom cover selection requires an existing Folio upload", %{path: path} do
    profile = insert(:profile, user: insert(:user, email: @owner), booking_theme: "4")
    project = %{"theme" => %{"name" => "folio", "settings" => %{"cover_value" => "custom"}}}
    stage(path, %{@owner => %{}}, project)
    assert_invalid_project(path)

    upload = "themes/#{profile.id}/4/images/saved-cover.png"

    row =
      seed_settings(profile, "4", %{"cover_value" => "artistic-studio", "cover_path" => upload})

    assert {:ok, %Report{ok: true, changed: true} = check} =
             no_writes(fn -> reconcile(path, true) end)

    assert resource(check, @owner) == :would_update
    assert {:ok, %Report{ok: true, changed: true}} = reconcile(path, false)
    assert %{"cover_value" => "custom", "cover_path" => ^upload} = settings(profile, "4")
    assert ThemeCustomizations.get_by_profile_and_theme(profile.id, "4").id == row.id
    assert {:ok, %Report{ok: true, changed: false}} = no_writes(fn -> reconcile(path, false) end)
  end

  defp assert_invalid_project(path) do
    for check? <- [true, false] do
      assert {:error,
              %Report{ok: false, changed: false, changes_may_have_occurred: false} = report} =
               no_writes(fn -> reconcile(path, check?) end)

      assert report.accounts == %{}

      assert report.errors == [
               %{account: nil, resource: "manifest", code: :unsupported_theme_option}
             ]
    end
  end

  defp seed_settings(profile, theme, attrs) do
    assert {:ok, row} = ThemeCustomizations.upsert_theme_customization(profile.id, theme, attrs)
    row
  end

  defp settings(profile, theme) do
    ThemeCustomizations.get_by_profile_and_theme(profile.id, theme).settings
  end

  defp quill(attrs), do: %{"theme" => %{"name" => "quill", "settings" => attrs}}

  defp stage(path, accounts, brand) do
    data = %{schema_version: 1, project_id: @project, accounts: accounts, branding: brand}
    File.write!(path, Jason.encode!(data))
    File.chmod!(path, 0o600)
  end

  defp reconcile(path, check?), do: Provisioning.reconcile_branding_file(path, check: check?)

  defp resource(report, email), do: report.accounts[email].resources["branding"].status

  defp no_writes(fun) do
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:tymeslot, :repo, :query],
        &__MODULE__.observe_query/4,
        {self(), ref}
      )

    try do
      result = fun.()
      assert_received {^ref, :read}
      refute_received {^ref, :write}
      result
    after
      :telemetry.detach(ref)
    end
  end

  @doc false
  @spec observe_query(term(), map(), map(), {pid(), reference()}) :: :ok
  def observe_query(_event, _time, %{query: query}, {pid, ref}) do
    if self() == pid do
      case String.split(query, " ", parts: 2) do
        ["SELECT", _rest] -> send(pid, {ref, :read})
        [verb, _rest] when verb in ["INSERT", "UPDATE", "DELETE"] -> send(pid, {ref, :write})
        _other -> :ok
      end
    end

    :ok
  end
end
