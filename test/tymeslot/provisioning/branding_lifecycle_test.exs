defmodule Tymeslot.Provisioning.BrandingLifecycleTest do
  @moduledoc """
  Exercises staged project branding, persistence and the public booking view
  through the native theme and upload paths.
  """

  use TymeslotWeb.LiveCase, async: false

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 2]
  import Tymeslot.Factory

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.CalendarMock
  alias Tymeslot.DnsResolverMock
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Profiles
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.Report
  alias Tymeslot.Security.Password
  alias Tymeslot.Test.{MediaFixtures, UploadRoot}
  alias Tymeslot.ThemeCustomizations

  @moduletag :themes
  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag sync: [:app_env, :file_system]

  @project "studio"
  @owner "owner@example.com"
  @second "second@example.com"
  @override "override@example.com"
  @paper "3"
  @quill "1"

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)

    Mox.stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start_date, _end_date ->
      {:ok, []}
    end)

    Mox.stub(CalendarMock, :get_booking_integration_info, fn _user_id ->
      {:error, :no_integration}
    end)

    %{
      path: Path.join(dir, "provision.json"),
      upload_root: UploadRoot.isolate("provisioned_branding"),
      hash: Password.hash_password("Fixture password for a new profile")
    }
  end

  test "inheriting accounts render independent Paper logos and an account can override its logo and settings",
       %{conn: conn, path: path, hash: hash, upload_root: root} do
    project_image = MediaFixtures.read!("gps.png")
    override_image = MediaFixtures.read!("gps_portrait.jpg")
    project_logo = asset(path, "studio.png", project_image)
    override_logo = asset(path, "override.jpg", override_image)

    declarations = %{
      @owner => account(hash, "studio-owner"),
      @second => account(hash, "studio-second"),
      @override =>
        Map.put(account(hash, "studio-override"), "branding", %{
          "logo" => override_logo,
          "theme" => %{
            "name" => "paper",
            "settings" => %{"color_scheme" => "paper_rose"}
          }
        })
    }

    stage(path, @project, declarations, paper(project_logo))

    assert %Report{ok: true, changed: true} =
             preview = no_writes(fn -> reconcile(path, true) end)

    assert uploads(root) == []
    assert {:error, :not_found} = UserQueries.get_user_by_email(@owner)

    assert %Report{ok: true, changed: true} = applied = reconcile(path, false)

    entries =
      for email <- [@owner, @second, @override] do
        assert resource(preview, email) == :would_create
        assert resource(applied, email) == :created
        assert applied.accounts[email].booking.page_published

        {profile, row} = paper_brand(email)
        assert profile.booking_theme == @paper
        assert row.booking_page_id == nil

        {expected_colour, source} =
          if email == @override,
            do: {"paper_rose", override_logo},
            else: {"paper_ocean", project_logo}

        assert row.settings["color_scheme"] == expected_colour
        assert row.settings["colour_mode"] == "dark"
        logo = scoped_logo(profile, row)
        assert row.installed_logo_path == logo
        assert row.logo_source_sha256 == source["sha256"]
        assert_rendered_logo(conn, profile, logo)
        {email, logo}
      end
      |> Map.new()

    assert map_size(entries) == 3
    assert length(Enum.uniq(Map.values(entries))) == 3
    assert file_bytes(entries[@owner]) == file_bytes(entries[@second])
    refute file_bytes(entries[@owner]) == file_bytes(entries[@override])
    assert MediaFixtures.image_metadata_fields(file_bytes(entries[@owner])) == []
    assert MediaFixtures.image_metadata_fields(file_bytes(entries[@override])) == []
    assert File.read!(Path.join(Path.dirname(path), "studio.png")) == project_image
    assert File.read!(Path.join(Path.dirname(path), "override.jpg")) == override_image
  end

  test "identical source bytes under a new staged name skip both writes and upload replacement",
       %{path: path, hash: hash, upload_root: root} do
    image = MediaFixtures.read!("gps.png")
    accounts = %{@owner => account(hash, "studio-owner")}

    stage(path, @project, accounts, paper(asset(path, "studio.png", image)))
    assert %Report{ok: true, changed: true} = reconcile(path, false)

    {profile, _row} = paper_brand(@owner)

    assert {:ok, _settings} =
             ThemeCustomizations.upsert_theme_customization(profile.id, @paper, %{
               "font" => "plex"
             })

    {^profile, row} = paper_brand(@owner)
    logo = scoped_logo(profile, row)
    bytes = file_bytes(logo)
    files = uploads(root)
    assert length(files) == 1

    stage(path, @project, accounts, paper(asset(path, "renamed.png", image)))

    for check? <- [true, false] do
      assert %Report{ok: true, changed: false} =
               repeated = no_writes(fn -> reconcile(path, check?) end)

      assert resource(repeated, @owner) == :unchanged
      assert paper_brand(@owner) == {profile, row}
      assert row.settings["font"] == "plex"
      assert uploads(root) == files
      assert file_bytes(logo) == bytes
    end
  end

  test "a replacement cleans the prior file and reapply repairs missing or dashboard-replaced logos",
       %{path: path, hash: hash, upload_root: root} do
    image = MediaFixtures.read!("gps.png")
    replacement = MediaFixtures.read!("gps_portrait.jpg")
    accounts = %{@owner => account(hash, "studio-owner")}

    first_logo = asset(path, "studio.png", image)
    managed_logo = asset(path, "replacement.jpg", replacement)
    stage(path, @project, accounts, paper(first_logo))
    assert %Report{ok: true} = reconcile(path, false)
    {profile, row} = paper_brand(@owner)
    original_path = scoped_logo(profile, row)

    stage(path, @project, accounts, paper(managed_logo))
    replacement_path = reconcile_replacement(path, root, original_path)

    File.rm!(UploadRoot.path(replacement_path))
    repaired_path = reconcile_replacement(path, root, replacement_path)

    assert {:ok, dashboard} =
             ThemeCustomizations.attach_asset(profile.id, @paper, :logo_path, %{
               path: MediaFixtures.temp_copy!("gps.png"),
               filename: "dashboard.png"
             })

    dashboard_path = scoped_logo(profile, dashboard)
    refute File.exists?(UploadRoot.path(repaired_path))
    restored_path = reconcile_replacement(path, root, dashboard_path)

    assert MediaFixtures.image_dimensions(file_bytes(restored_path)) == {16, 32}
  end

  test "a different theme uses its own settings and named pages and other projects remain isolated",
       %{path: path, hash: hash, upload_root: root} do
    other_accounts = %{@second => account(hash, "other-studio")}
    other_logo = asset(path, "independent.png", MediaFixtures.read!("gps.png"))
    stage(path, "other-studio", other_accounts, paper(other_logo))
    assert %Report{ok: true} = reconcile(path, false)
    {other_profile, other_brand} = paper_brand(@second)
    other_path = scoped_logo(other_profile, other_brand)

    profile = insert(:profile, user: insert(:user, email: @owner), booking_theme: @paper)
    page = insert(:booking_page, profile: profile, booking_theme: @paper)
    named_scope = {profile.id, page.id}

    assert {:ok, named_brand} =
             ThemeCustomizations.upsert_theme_customization(named_scope, @paper, %{
               "color_scheme" => "paper_forest",
               "font" => "plex"
             })

    {:ok, _old_row} =
      ThemeCustomizations.upsert_theme_customization(profile.id, @quill, %{
        "color_scheme" => "rose",
        "background_type" => "gradient",
        "background_value" => "gradient_2"
      })

    stage(
      path,
      @project,
      %{
        @owner => %{
          "branding" => %{
            "theme" => %{"name" => "quill", "settings" => %{"color_scheme" => "forest"}}
          }
        }
      },
      paper()
    )

    assert %Report{ok: true, changed: true} = reconcile(path, false)
    assert Profiles.get_profile(profile.user_id).booking_theme == @quill

    assert %{"color_scheme" => "forest", "background_value" => "gradient_2"} =
             ThemeCustomizations.get_by_profile_and_theme(profile.id, @quill).settings

    assert ThemeCustomizations.get_by_profile_and_theme(named_scope, @paper) == named_brand
    assert paper_brand(@second) == {other_profile, other_brand}
    assert uploads(root) == [UploadRoot.path(other_path)]
  end

  test "logo-only declarations use the owner's current theme and reject new accounts using default Quill",
       %{path: path, hash: hash, upload_root: root} do
    logo = asset(path, "studio.png", MediaFixtures.read!("gps.png"))
    owner = insert(:user, email: @owner)
    profile = insert(:profile, user: owner, booking_theme: @paper)

    stage(path, @project, %{@owner => %{}, @second => account(hash, "new-owner")}, %{
      "logo" => logo
    })

    for check? <- [true, false] do
      assert {:error, %Report{ok: false, changed: false} = report} =
               no_writes(fn -> Provisioning.reconcile_branding_file(path, check: check?) end)

      assert %{account: @second, resource: "branding", code: :unsupported_theme_option} in report.errors
      assert resource(report, @owner) == :blocked
      assert uploads(root) == []
      assert ThemeCustomizations.get_by_profile_and_theme(profile.id, @paper) == nil
    end

    stage(path, @project, %{@owner => %{}}, %{"logo" => logo})
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    {stored_profile, row} = paper_brand(@owner)
    assert stored_profile.booking_theme == @paper
    assert uploads(root) == [UploadRoot.path(scoped_logo(stored_profile, row))]
  end

  test "an invalid staged logo leaves the existing theme, row and image intact",
       %{path: path, hash: hash, upload_root: root} do
    accounts = %{@owner => account(hash, "studio-owner")}
    logo = asset(path, "valid.png", MediaFixtures.read!("gps.png"))
    stage(path, @project, accounts, paper(logo))
    assert %Report{ok: true} = reconcile(path, false)
    {profile, row} = paper_brand(@owner)
    logo = scoped_logo(profile, row)
    bytes = file_bytes(logo)

    stage(path, @project, accounts, paper(asset(path, "malformed.png", "Invalid image")))

    for check? <- [true, false] do
      assert {:error, %Report{ok: false, changed: false} = report} =
               no_writes(fn -> Provisioning.reconcile_branding_file(path, check: check?) end)

      assert %{account: @owner, resource: "branding", code: :invalid_logo} in report.errors
      assert paper_brand(@owner) == {profile, row}
      assert uploads(root) == [UploadRoot.path(logo)]
      assert file_bytes(logo) == bytes
    end
  end

  test "named schemes replace a dashboard palette and converge even when the name was already stored",
       %{path: path, hash: hash} do
    accounts = %{@owner => account(hash, "studio-owner")}
    stage(path, @project, accounts, paper())
    assert %Report{ok: true} = reconcile(path, false)
    {profile, _row} = paper_brand(@owner)

    assert {:ok, seeded} =
             ThemeCustomizations.apply_option(profile.id, @paper, :palette, %{
               "field" => "seed",
               "value" => "#ff6b35"
             })

    assert seeded.settings["color_scheme"] == "paper_ocean"
    assert seeded.settings["custom_palette_seed"] == "#ff6b35"

    stage(path, @project, accounts, palette_brand(%{"font" => "plex"}))
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    {^profile, preserved} = paper_brand(@owner)
    assert preserved.settings["custom_palette_seed"] == "#ff6b35"
    assert preserved.settings["color_scheme"] == "paper_ocean"

    stage(path, @project, accounts, paper())
    preview = no_writes(fn -> reconcile(path, true) end)
    assert resource(preview, @owner) == :would_update
    assert paper_brand(@owner) == {profile, preserved}
    assert resource(reconcile(path, false), @owner) == :updated
    {^profile, settled} = paper_brand(@owner)
    refute Map.has_key?(settled.settings, "custom_palette_seed")
    assert settled.settings["color_scheme"] == "paper_ocean"
    assert settled.settings["font"] == "plex"

    for check? <- [true, false] do
      assert %Report{ok: true, changed: false} =
               repeated = no_writes(fn -> reconcile(path, check?) end)

      assert resource(repeated, @owner) == :unchanged
      assert paper_brand(@owner) == {profile, settled}
    end
  end

  test "rejects invalid schemes and conflicting palette declarations before writes",
       %{path: path, hash: hash} do
    accounts = %{@owner => account(hash, "studio-owner")}
    stage(path, @project, accounts, paper())
    assert %Report{ok: true} = reconcile(path, false)
    {profile, _row} = paper_brand(@owner)

    # Older saved custom palettes can carry an arbitrary inactive scheme name.
    assert {:ok, seeded} =
             ThemeCustomizations.upsert_theme_customization(profile.id, @paper, %{
               "color_scheme" => "invalid-preset",
               "custom_palette_seed" => "#ff6b35"
             })

    conflicting =
      palette_brand(%{"color_scheme" => "paper_rose", "custom_palette_seed" => "#ff6b35"})

    covered_by_override = put_in(accounts[@owner]["branding"], paper())

    invalid_scheme = palette_brand(%{"color_scheme" => "invalid-preset"})

    for {declarations, brand, reads?} <- [
          {accounts, invalid_scheme, false},
          {accounts, conflicting, false},
          {covered_by_override, conflicting, false},
          {covered_by_override, invalid_scheme, false},
          {put_in(accounts[@owner]["branding"], conflicting), paper(), true},
          {put_in(accounts[@owner]["branding"], invalid_scheme), paper(), true}
        ],
        check? <- [true, false] do
      stage(path, @project, declarations, brand)

      assert {:error, %Report{ok: false, changed: false} = report} =
               no_writes(
                 fn -> Provisioning.reconcile_branding_file(path, check: check?) end,
                 reads?
               )

      assert Enum.any?(report.errors, &(&1.code == :unsupported_theme_option))
      assert paper_brand(@owner) == {profile, seeded}
    end
  end

  test "an account font override cannot hide an invalid unnamed project font",
       %{path: path, upload_root: root} do
    owner = insert(:user, email: @owner, verified_at: DateTime.utc_now(:second))
    profile = insert(:profile, user: owner, booking_theme: @paper)
    logo = asset(path, "studio.png", MediaFixtures.read!("gps.png"))

    project = %{"theme" => %{"settings" => %{"font" => "unsupported"}}, "logo" => logo}

    with_scoped_config(:tymeslot,
      custom_sender_enabled: true,
      dns_resolver_module: DnsResolverMock
    )

    observer = self()

    Mox.stub(DnsResolverMock, :resolve_public, fn _url, _opts ->
      send(observer, :provider_dns)
      {:error, {:unresolved, :nxdomain}}
    end)

    Mox.stub(HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      send(observer, :provider_http)
      {:error, %Mint.TransportError{reason: :timeout}}
    end)

    accounts = %{
      @owner => %{
        "profile" => %{"full_name" => "Would change"},
        "branding" => %{"theme" => %{"name" => "paper", "settings" => %{"font" => "inter"}}},
        "smtp" => %{
          "host" => "smtp.example.com",
          "security" => "starttls",
          "username" => "fixture-smtp",
          "password" => "fixture-smtp-password",
          "from_address" => "bookings@example.com",
          "from_name" => "Bookings"
        },
        "calendars" => %{
          "work" => %{
            "name" => "Work",
            "provider" => "caldav",
            "base_url" => "https://dav.example.com",
            "username" => "fixture-dav",
            "password" => "fixture-dav-password"
          }
        }
      }
    }

    stage(path, @project, accounts, project)

    for check? <- [true, false] do
      assert {:error,
              %Report{ok: false, changed: false, changes_may_have_occurred: false} = report} =
               no_writes(fn -> Provisioning.reconcile_calendars_file(path, check: check?) end)

      assert report.accounts == %{}

      assert report.errors == [
               %{account: nil, resource: "manifest", code: :unsupported_theme_option}
             ]

      assert ThemeCustomizations.get_by_profile_and_theme(profile.id, @paper) == nil
      assert uploads(root) == []
      refute_received :provider_dns
      refute_received :provider_http
    end

    valid_project = put_in(project, ["theme", "settings", "font"], "plex")
    stage(path, @project, accounts, valid_project)

    assert {:ok, %Report{ok: true} = preview} =
             no_writes(fn -> Provisioning.reconcile_calendars_file(path, check: true) end)

    for name <- ["smtp", "calendars.work"] do
      assert preview.accounts[@owner].resources[name] == %{
               status: :would_create,
               verification: :deferred
             }
    end

    refute_received :provider_dns
    refute_received :provider_http
  end

  test "an unnamed project setting can inherit stored context across different themes",
       %{path: path, hash: hash} do
    paper = insert(:profile, user: insert(:user, email: @owner), booking_theme: @paper)
    quill = insert(:profile, user: insert(:user, email: @second), booking_theme: @quill)

    assert {:ok, _settings} =
             ThemeCustomizations.upsert_theme_customization(quill.id, @quill, %{
               "background_type" => "color",
               "background_value" => "#123456"
             })

    seed = "#ff6b35"
    project = %{"theme" => %{"settings" => %{"custom_palette_seed" => seed}}}

    accounts = %{
      @owner => %{"branding" => %{"theme" => %{"settings" => %{"font" => "inter"}}}},
      @second => %{
        "branding" => %{"theme" => %{"settings" => %{"background_value" => "#654321"}}}
      },
      @override => account(hash, "new-default-theme")
    }

    stage(path, @project, accounts, project)

    assert %Report{ok: true, changed: true} = no_writes(fn -> reconcile(path, true) end)
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    assert %Report{ok: true, changed: false} = no_writes(fn -> reconcile(path, false) end)

    assert %{"custom_palette_seed" => ^seed, "font" => "inter"} =
             ThemeCustomizations.get_by_profile_and_theme(paper.id, @paper).settings

    assert %{"custom_palette_seed" => ^seed, "background_value" => "#654321"} =
             ThemeCustomizations.get_by_profile_and_theme(quill.id, @quill).settings

    assert {:ok, created} = UserQueries.get_user_by_email(@override)
    assert %{id: id, booking_theme: @quill} = Profiles.get_profile(created.id)

    assert %{"custom_palette_seed" => ^seed} =
             ThemeCustomizations.get_by_profile_and_theme(id, @quill).settings

    # A partial project setting must be valid in the saved background context.
    stage(path, @project, Map.take(accounts, [@second]), %{
      "theme" => %{"settings" => %{"background_value" => "#345678"}}
    })

    assert %Report{ok: true} = no_writes(fn -> reconcile(path, true) end)
    assert %Report{ok: true, changed: false} = no_writes(fn -> reconcile(path, false) end)
  end

  test "an account palette overrides the entire inherited palette in either direction",
       %{path: path, hash: hash} do
    accounts = %{@owner => account(hash, "studio-owner")}
    scheme = palette_brand(%{"color_scheme" => "paper_rose"})
    custom = palette_brand(%{"custom_palette_seed" => "#ff6b35"})

    stage(path, @project, put_in(accounts[@owner]["branding"], scheme), custom)
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    {_profile, row} = paper_brand(@owner)
    assert row.settings["color_scheme"] == "paper_rose"
    refute Map.has_key?(row.settings, "custom_palette_seed")

    stage(path, @project, put_in(accounts[@owner]["branding"], custom), paper())
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    {_profile, row} = paper_brand(@owner)
    assert row.settings["custom_palette_seed"] == "#ff6b35"
    assert row.settings["color_scheme"] == "paper_rose"
    assert %Report{ok: true, changed: false} = no_writes(fn -> reconcile(path, false) end)
  end

  defp palette_brand(settings), do: %{"theme" => %{"name" => "paper", "settings" => settings}}

  defp reconcile_replacement(path, root, old_path) do
    assert %Report{ok: true, changed: true} =
             preview = no_writes(fn -> reconcile(path, true) end)

    assert resource(preview, @owner) == :would_update
    assert %Report{ok: true, changed: true} = applied = reconcile(path, false)
    assert resource(applied, @owner) == :updated
    {profile, row} = paper_brand(@owner)
    new_path = scoped_logo(profile, row)
    refute new_path == old_path
    refute File.exists?(UploadRoot.path(old_path))
    assert uploads(root) == [UploadRoot.path(new_path)]
    new_path
  end

  defp assert_rendered_logo(conn, profile, logo) do
    insert(:calendar_integration, user: profile.user, is_active: true)
    selector = ".paper-brand img.paper-logo[src='/uploads/#{logo}']"

    assert {:ok, view, _html} = live(conn, ~p"/#{profile.username}")
    assert has_element?(view, selector)

    embedded = put_req_header(conn, "referer", "https://studio.example.com/home")
    assert {:ok, popup, _html} = live(embedded, ~p"/#{profile.username}?embed=1")
    assert has_element?(popup, selector)
    assert :sys.get_state(popup.pid).socket.assigns.embedded

    asset_conn = get(build_conn(), "/uploads/" <> logo)
    assert response(asset_conn, 200) == file_bytes(logo)
  end

  defp account(hash, username) do
    %{
      "account" => %{"password_hash" => hash},
      "profile" => %{"username" => username, "allowed_embed_domains" => ["studio.example.com"]}
    }
  end

  defp paper(logo \\ nil) do
    brand = %{
      "theme" => %{
        "name" => "paper",
        "settings" => %{"color_scheme" => "paper_ocean", "colour_mode" => "dark"}
      }
    }

    if logo, do: Map.put(brand, "logo", logo), else: brand
  end

  defp paper_brand(email) do
    assert {:ok, user} = UserQueries.get_user_by_email(email)
    assert profile = Profiles.get_profile(user.id)
    assert brand = ThemeCustomizations.get_by_profile_and_theme(profile.id, @paper)
    {profile, brand}
  end

  defp scoped_logo(profile, row) do
    assert logo = row.settings["logo_path"]
    assert logo =~ ~r{\Athemes/#{profile.id}/3/images/}
    assert {:ok, %File.Stat{type: :regular}} = File.lstat(UploadRoot.path(logo))
    logo
  end

  defp asset(manifest_path, name, bytes) do
    path = Path.join(Path.dirname(manifest_path), name)
    File.write!(path, bytes)
    File.chmod!(path, 0o600)
    %{"file" => name, "sha256" => :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)}
  end

  defp stage(path, project, accounts, brand) do
    manifest = %{schema_version: 1, project_id: project, accounts: accounts, branding: brand}
    File.write!(path, Jason.encode!(manifest))
    File.chmod!(path, 0o600)
  end

  defp reconcile(path, check?) do
    assert {:ok, report} = Provisioning.reconcile_branding_file(path, check: check?)
    report
  end

  defp resource(report, email), do: report.accounts[email].resources["branding"].status

  defp uploads(root), do: root |> Path.join("**/*.*") |> Path.wildcard()
  defp file_bytes(path), do: path |> UploadRoot.path() |> File.read!()

  defp no_writes(fun, reads? \\ true) do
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
      if reads?, do: assert_received({^ref, :read}), else: refute_received({^ref, :read})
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
