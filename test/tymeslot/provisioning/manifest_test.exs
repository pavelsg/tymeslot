defmodule Tymeslot.Provisioning.ManifestTest do
  use ExUnit.Case, async: true

  alias Tymeslot.Provisioning.Manifest

  @moduletag :infrastructure
  @moduletag :unit

  @project "aihelp"
  @email "info@aihelp.lv"
  @base %{"schema_version" => 1, "project_id" => @project, "accounts" => %{@email => %{}}}

  test "decodes the v1 wire shape, normalizes the email key and preserves supplied lists" do
    logo = %{"file" => "assets/logo.png", "sha256" => String.duplicate("a", 64)}

    branding = %{
      "theme" => %{"name" => "paper", "settings" => %{"color_scheme" => "paper_ocean"}},
      "logo" => logo
    }

    account = %{
      "account" => %{"name" => "Rīgas birojs", "locale" => "en", "password_hash" => "secret"},
      "profile" => %{
        "full_name" => "Rīgas birojs",
        "username" => "riga",
        "timezone" => "Europe/Riga",
        "content_locale" => "en",
        "allowed_embed_domains" => []
      },
      "branding" => %{"theme" => %{"settings" => %{"colour_mode" => "light"}}},
      "smtp" => %{
        "enabled" => true,
        "host" => "smtp.example.org",
        "security" => "starttls",
        "username" => @email,
        "password" => "smtp fixture",
        "from_address" => @email,
        "from_name" => "Rīgas birojs"
      },
      "calendars" => %{
        "work-2" => %{
          "provider" => "caldav",
          "name" => "Work calendar",
          "username" => @email,
          "password" => "calendar fixture",
          "base_url" => "https://dav.example.org",
          "calendar_paths" => ["/dav/calendars/work/"],
          "enabled" => false
        }
      }
    }

    other = %{"calendars" => %{"work-2" => %{}}}

    manifest =
      @base
      |> Map.put("branding", branding)
      |> Map.put("accounts", %{" INFO@AIHELP.LV " => account, "other@aihelp.lv" => other})

    assert {:ok, %Manifest{accounts: accounts, branding: ^branding, project_id: @project}} =
             decode(manifest)

    assert accounts == %{@email => account, "other@aihelp.lv" => other}
  end

  test "leaves omitted fields unmanaged for the state-dependent preflight" do
    assert {:ok, %Manifest{branding: nil, accounts: %{@email => %{}}}} = decode(@base)
    partial = %{"smtp" => %{"enabled" => false}, "profile" => %{"allowed_embed_domains" => []}}
    assert {:ok, %Manifest{accounts: %{@email => ^partial}}} = decode_account(partial)
  end

  test "checks the project ID independently of unrelated errors" do
    longest = "a" <> String.duplicate("2", 19)

    for id <- ["a", "b-", "eu-west-2", longest] do
      assert Manifest.valid_project_id?(id)
      assert {:ok, %Manifest{project_id: ^id}} = decode(Map.put(@base, "project_id", id))
    end

    for id <- [nil, false, 1, "", " abc", "2acme", "-abc", "a_b", "a\n", "Aa", longest <> "b"] do
      refute Manifest.valid_project_id?(id)
      assert {:error, nil, :invalid_manifest} = decode(Map.put(@base, "project_id", id))
    end

    assert {:error, nil, :invalid_manifest} = decode(Map.delete(@base, "project_id"))
    assert {:error, @project, :invalid_manifest} = decode(Map.delete(@base, "schema_version"))

    assert {:error, nil, :invalid_manifest} =
             Manifest.decode(~S|{"project_id":"aihelp","\u0070roject_id":"aihelp"}|)
  end

  test "rejects malformed UTF-8, JSON, non-object documents and ambiguous input" do
    for input <- [<<255>>, ~S|{"a":"\uDC00"}|, "{", "[]", "null", 42, %{}] do
      assert {:error, nil, :invalid_manifest} = Manifest.decode(input)
    end

    valid = Jason.encode!(@base)
    assert {:error, nil, :invalid_manifest} = Manifest.decode(valid <> valid)
  end

  test "requires exact integer version 1 and at least one declared account" do
    for version <- [1.0, "1", 2, nil, false] do
      assert {:error, @project, :invalid_manifest} =
               decode(Map.put(@base, "schema_version", version))
    end

    for accounts <- [%{}, [], nil, %{"no-mail" => %{}}, %{@email => []}, %{@email => false}] do
      assert {:error, @project, :invalid_manifest} = decode(Map.put(@base, "accounts", accounts))
    end
  end

  test "catches duplicate keys at every object depth, including escaped equivalent keys" do
    for json <- [
          ~S|{"project_id":"aihelp","schema_version":2,"schema_version":1,"accounts":{"info@aihelp.lv":{}}}|,
          with_accounts(~S|"info@aihelp.lv":{},"info@aihelp.lv":{}|),
          with_accounts(~S|"info@aihelp.lv":{}," INFO@aihelp.LV ":{}|),
          with_account(~S|"smtp":{"password":"one","p\u0061ssword":"two"}|),
          with_account(~S|"branding":{"theme":{"settings":{"font":"inter","font":"system"}}}|),
          with_account(~S|"calendars":{"work":{},"work":{}}|),
          with_account(~S|"calendars":{"work":{"name":"one","name":"two"}}|)
        ] do
      assert {:error, @project, :invalid_manifest} = Manifest.decode(json)
    end
  end

  test "rejects nulls, coerced scalars, arrays of nonstrings, and invalid credential shapes" do
    for resource <- [
          %{"profile" => nil},
          %{"profile" => %{"username" => true}},
          %{"profile" => %{"allowed_embed_domains" => "aihelp.lv"}},
          %{"profile" => %{"allowed_embed_domains" => [nil]}},
          %{"account" => %{"password_hash" => []}},
          %{"smtp" => %{"enabled" => "false"}},
          %{"smtp" => %{"password" => "pass\0word"}},
          %{"smtp" => %{"password" => %{"vault" => "key"}}},
          %{"calendars" => %{"work" => %{"enabled" => 1}}},
          %{"calendars" => %{"work" => %{"calendar_paths" => ["/work/\0"]}}},
          %{"calendars" => %{"work" => %{"calendar_paths" => ["/work/", false]}}},
          %{"branding" => %{"theme" => %{"settings" => %{"font" => 2}}}},
          %{"branding" => %{"theme" => %{"settings" => []}}},
          %{"branding" => %{"logo" => %{}}},
          %{"branding" => %{"logo" => %{"file" => "assets/logo.jpg"}}},
          %{"branding" => %{"logo" => %{"file" => [], "sha256" => "fixture"}}}
        ] do
      assert {:error, @project, :invalid_manifest} = decode_account(resource)
    end
  end

  test "only accepts v1 fields, including theme options exposed through the catalog" do
    assert {:error, @project, :invalid_manifest} = decode(Map.put(@base, "extra", "key"))

    for resource <- [
          %{"meeting_types" => []},
          %{"account" => %{"verified_at" => "now"}},
          %{"account" => %{"is_admin" => true}},
          %{"branding" => %{"custom_domain" => "aihelp.lv"}},
          %{"smtp" => %{"port" => 587}},
          %{"calendars" => %{"work" => %{"is_active" => false}}},
          %{"branding" => %{"theme" => %{"settings" => %{"not_an_option" => "x"}}}}
        ] do
      assert {:error, @project, :invalid_manifest} = decode_account(resource)
    end

    for path <- ~w(logo_path cover_path background_image_path background_video_path) do
      assert {:error, @project, :invalid_manifest} =
               decode_account(%{
                 "branding" => %{"theme" => %{"settings" => %{path => "stored.jpg"}}}
               })
    end
  end

  test "requires stable nonempty calendar slugs" do
    assert Manifest.valid_calendar_key?(String.duplicate("x", 255))

    for key <- [
          "",
          "Work",
          " work ",
          "work.2",
          "../work",
          "-work",
          "work--2",
          "work-",
          "work\n",
          String.duplicate("x", 256)
        ] do
      refute Manifest.valid_calendar_key?(key)

      assert {:error, @project, :invalid_manifest} =
               decode_account(%{"calendars" => %{key => %{}}})
    end
  end

  test "neither inspect nor parser failures expose credentials, hashes or manifest contents" do
    secret = "fixture-sensitive-café"
    raw = %{"account" => %{"password_hash" => secret}, "smtp" => %{"password" => secret}}
    assert {:ok, manifest} = decode_account(raw)
    refute inspect(manifest) =~ secret
    refute inspect(manifest) =~ @email
    assert {:error, nil, :invalid_manifest} = Manifest.decode(~s({"password":"#{secret}"))
  end

  defp decode(data), do: data |> Jason.encode!() |> Manifest.decode()
  defp decode_account(data), do: decode(put_in(@base, ["accounts", @email], data))

  defp with_accounts(entries),
    do: ~s({"schema_version":1,"project_id":"aihelp","accounts":{#{entries}}})

  defp with_account(fields), do: with_accounts(~s("#{@email}":{#{fields}}))
end
