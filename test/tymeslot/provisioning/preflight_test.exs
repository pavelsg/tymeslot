defmodule Tymeslot.Provisioning.PreflightTest do
  use Tymeslot.DataCase, async: true

  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.{Branding, Manifest}
  alias Tymeslot.Test.MediaFixtures

  @moduletag :infrastructure
  @moduletag :tmp_dir

  @email "owner@example.com"
  @other "second@example.org"

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{path: Path.join(dir, "manifest.json")}
  end

  test "requires exactly one explicit boolean check option" do
    for opts <- [
          [],
          [check: nil],
          [check: "false"],
          [check: 1],
          [check: true, check: true],
          [check: false, extra: true],
          %{check: true},
          nil
        ] do
      assert {:error, :invalid_options} = Provisioning.preflight_file("unavailable", opts)
    end

    for mode <- [true, false] do
      assert {:error, report} = Provisioning.preflight_file("relative.json", check: mode)
      assert report.project_id == nil
      assert report.accounts == %{}
      assert report.errors == [%{account: nil, resource: "manifest", code: :invalid_manifest}]
    end
  end

  test "reports valid project ID for a readable manifest with an invalid nested type", %{
    path: path
  } do
    stage(path, %{@email => %{"profile" => %{"timezone" => 3}}})
    assert {:error, report} = Provisioning.preflight_file(path, check: false)
    assert report.project_id == "example"
    assert report.accounts == %{}
    refute report.changed
  end

  test "requires the creation-only hash only for missing accounts, including mixed-case lookups",
       %{path: path} do
    user = insert(:unverified_user, email: "Owner@Example.com", is_admin: true)
    good_hash = build(:user).password_hash

    for hash <- [good_hash, String.replace_prefix(good_hash, "$2b$", "$2a$")] do
      data = %{
        @email => %{"account" => %{"password_hash" => "ignored"}},
        @other => %{"account" => %{"password_hash" => hash}}
      }

      stage(path, data)
      assert {:ok, %Manifest{}} = Provisioning.preflight_file(path, check: true)
    end

    stage(path, %{@email => %{}, @other => %{}})
    assert {:error, report} = Provisioning.preflight_file(path, check: false)
    assert problem?(report, @other, "account", :initial_hash_required)
    assert report.accounts[@email].booking.page_published == false
    assert report.accounts[@other].booking.page_published == nil
    assert Repo.reload!(user) == user
  end

  test "refuses a pending deletion and preserves the existing publication stamp", %{path: path} do
    now = DateTime.utc_now(:second)
    user = insert(:user, email: @email, deletion_scheduled_at: now)
    insert(:profile, user: user, booking_page_published_at: now)

    stage(path, %{@email => %{}})
    assert {:error, report} = Provisioning.preflight_file(path, check: true)
    assert report.accounts[@email].booking.page_published
    assert problem?(report, @email, "account", :account_claim_conflict)
    assert report.accounts[@email].resources["profile"].status == :blocked
  end

  test "checks duplicate declarations and native username occupancy across the entire project", %{
    path: path
  } do
    user = insert(:user, email: @email)
    insert(:profile, user: user, username: "existing-team")
    insert(:user, email: @other)

    stage(path, %{
      @email => %{"profile" => %{"username" => "same-name"}},
      @other => %{"profile" => %{"username" => " Same-Name "}}
    })

    assert {:error, duplicates} = Provisioning.preflight_file(path, check: false)

    for email <- [@email, @other],
        do: assert(problem?(duplicates, email, "profile", :username_conflict))

    stage(path, %{
      @email => %{"profile" => %{"username" => "existing-team"}},
      @other => %{"profile" => %{"username" => "existing-team2"}}
    })

    assert {:ok, _manifest} = Provisioning.preflight_file(path, check: true)

    stage(path, %{@other => %{"profile" => %{"username" => "existing-team"}}})
    assert {:error, occupied} = Provisioning.preflight_file(path, check: true)
    assert problem?(occupied, @other, "profile", :username_conflict)
  end

  test "validates the supplied account and profile fields against native rules", %{path: path} do
    insert(:user, email: @email)
    # PostgreSQL limits varchar in Unicode codepoints. Each of these 128
    # graphemes would otherwise count as only one character.
    long_name = String.duplicate("e\u0301", 128)

    for {resource, fields} <- [
          {"account", %{"locale" => "made-up"}},
          {"account", %{"name" => String.duplicate("a", 256)}},
          {"account", %{"name" => long_name}},
          {"profile", %{"username" => "dashboard"}},
          {"profile", %{"timezone" => "Continent/unknown"}},
          {"profile", %{"content_locale" => "invalid"}},
          {"profile", %{"full_name" => String.duplicate("a", 256)}},
          {"profile", %{"full_name" => long_name}},
          {"profile", %{"allowed_embed_domains" => ["bad host.example.org"]}}
        ] do
      stage(path, %{@email => %{resource => fields}})
      result = Provisioning.preflight_file(path, check: true)
      assert {:error, report} = result, "expected refusal of #{inspect(fields)}"
      assert problem?(report, @email, resource, :invalid_manifest)
    end

    stage(path, %{
      @email => %{
        "profile" => %{
          "timezone" => "Europe/Riga",
          "content_locale" => "en",
          "allowed_embed_domains" => []
        }
      }
    })

    assert {:ok, _manifest} = Provisioning.preflight_file(path, check: false)
  end

  test "resolves project settings by effective theme, with an independent logo override" do
    project = %{
      "theme" => %{"settings" => %{"colour_mode" => "dark", "font" => "plex"}},
      "logo" => %{"file" => "project.png"}
    }

    account = %{
      "theme" => %{"name" => "paper", "settings" => %{"font" => "inter"}},
      "logo" => %{"file" => "override.png"}
    }

    paper = build(:profile, booking_theme: "3")

    assert Branding.effective(project, account, paper) ==
             %{
               name: "paper",
               settings: %{"colour_mode" => "dark", "font" => "inter"},
               logo: account["logo"]
             }

    assert Branding.effective(project, account, nil).settings == %{"font" => "inter"}
    assert Branding.effective(project, Map.delete(account, "logo"), nil).logo == project["logo"]
  end

  test "validates theme settings and staged logo against each effective profile including new owners",
       %{path: path} do
    user = insert(:user, email: @email)
    insert(:profile, user: user, booking_theme: "3")
    png = MediaFixtures.read!("gps.png")
    File.write!(Path.join(Path.dirname(path), "project.logo"), png)
    logo = %{"file" => "project.logo", "sha256" => Base.encode16(:crypto.hash(:sha256, png))}
    project = %{"logo" => logo}

    accounts = %{
      @email => %{},
      @other => %{"account" => %{"password_hash" => build(:user).password_hash}}
    }

    stage(path, accounts, project)
    assert {:error, incompatible} = Provisioning.preflight_file(path, check: true)
    assert problem?(incompatible, @other, "branding", :unsupported_theme_option)
    assert incompatible.accounts[@email].resources["branding"].status == :blocked

    accounts = put_in(accounts, [@other, "branding"], %{"theme" => %{"name" => "paper"}})
    stage(path, accounts, project)
    assert {:ok, _manifest} = Provisioning.preflight_file(path, check: true)

    for {theme, settings} <- [
          {"paper", %{"font" => "missing"}},
          {"quill", %{"font" => "inter"}},
          {"missing", %{}}
        ] do
      stage(path, %{@email => %{}}, %{"theme" => %{"name" => theme, "settings" => settings}})
      assert {:error, report} = Provisioning.preflight_file(path, check: true)
      assert problem?(report, nil, "manifest", :unsupported_theme_option)
    end
  end

  test "still validates a project logo that all accounts override", %{path: path} do
    insert(:user, email: @email)
    png = MediaFixtures.read!("gps.png")
    File.write!(Path.join(Path.dirname(path), "logo.png"), png)
    logo = %{"file" => "logo.png", "sha256" => Base.encode16(:crypto.hash(:sha256, png))}
    accounts = %{@email => %{"branding" => %{"logo" => logo, "theme" => %{"name" => "paper"}}}}

    stage(path, accounts, %{"logo" => Map.put(logo, "file", "absent.png")})
    assert {:error, report} = Provisioning.preflight_file(path, check: false)
    assert report.accounts == %{}
    assert problem?(report, nil, "manifest", :invalid_logo)
  end

  test "validates the declared project theme before resolving account overrides", %{path: path} do
    insert(:user, email: @email)

    paper = %{"name" => "paper", "settings" => %{"font" => "inter"}}

    accounts = %{
      @email => %{"branding" => %{"theme" => paper}},
      @other => %{
        "account" => %{"password_hash" => build(:user).password_hash},
        "branding" => %{"theme" => paper}
      }
    }

    for theme <- [
          %{"name" => "missing"},
          %{"name" => "quill", "settings" => %{"font" => "inter"}},
          %{"name" => "paper", "settings" => %{"font" => "unsupported"}}
        ],
        check <- [true, false] do
      stage(path, accounts, %{"theme" => theme})

      assert {:error, report} = Provisioning.preflight_file(path, check: check)
      assert report.accounts == %{}

      assert report.errors == [
               %{account: nil, resource: "manifest", code: :unsupported_theme_option}
             ]

      refute report.ok or report.changed or report.changes_may_have_occurred
    end

    for theme <- [
          %{"name" => "quill", "settings" => %{"background_value" => "gradient_2"}},
          %{"name" => "paper", "settings" => %{"font" => "plex"}}
        ] do
      stage(path, accounts, %{"theme" => theme})
      assert {:ok, _manifest} = Provisioning.preflight_file(path, check: true)
    end
  end

  test "an unnamed project theme must fit all current themes and the native default", %{
    path: path
  } do
    paper = insert(:user, email: @email)
    insert(:profile, user: paper, booking_theme: "3")

    project = %{"theme" => %{"settings" => %{"font" => "plex"}}}
    paper_override = %{"theme" => %{"name" => "paper", "settings" => %{"font" => "inter"}}}

    declarations = %{
      @email => %{},
      @other => %{
        "account" => %{"password_hash" => build(:user).password_hash},
        "branding" => paper_override
      }
    }

    for state <- [:new_profile, :existing_quill] do
      if state == :existing_quill do
        quill = insert(:user, email: @other)
        insert(:profile, user: quill, booking_theme: "1")
      end

      stage(path, declarations, project)

      for check? <- [true, false] do
        assert {:error, report} = Provisioning.preflight_file(path, check: check?)

        assert report.errors == [
                 %{account: nil, resource: "manifest", code: :unsupported_theme_option}
               ]

        assert report.accounts == %{}
        refute report.changed or report.changes_may_have_occurred
      end
    end
  end

  defp stage(path, accounts, branding \\ nil) do
    manifest = %{"project_id" => "example", "schema_version" => 1, "accounts" => accounts}
    manifest = if branding, do: Map.put(manifest, "branding", branding), else: manifest
    File.write!(path, Jason.encode!(manifest))
    File.chmod!(path, 0o600)
  end

  defp problem?(report, email, resource, code),
    do: %{account: email, resource: resource, code: code} in report.errors
end
