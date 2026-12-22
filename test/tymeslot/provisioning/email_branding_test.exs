defmodule Tymeslot.Provisioning.EmailBrandingTest do
  @moduledoc "Exercises project email brand preflight, ownership and concurrent reconciliation."

  use Tymeslot.DataCase, async: true

  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.{ClaimQueries, EmailBranding, EmailBrandSchema, Report}
  alias Tymeslot.Test.MediaFixtures
  alias Vix.Vips.Image, as: VipsImage

  @moduletag :emails
  @moduletag :tmp_dir
  @project "studio"
  @email "owner@example.com"

  setup %{tmp_dir: directory} do
    File.chmod!(directory, 0o700)
    %{path: Path.join(directory, "manifest.json")}
  end

  test "validates the name and accent before creating any claims, in both modes", %{path: path} do
    user = insert(:user, email: @email)

    for fields <- [
          %{"accent_color" => "blue"},
          %{"accent_color" => "#2563eb80"},
          %{"name" => "   "},
          %{"name" => "Company\nOther"},
          %{"name" => String.duplicate("a\u0301", 31)}
        ],
        check? <- [true, false] do
      stage(path, fields)

      assert {:error, %Report{ok: false, changed: false, accounts: %{}, errors: [error]}} =
               Provisioning.reconcile_branding_file(path, check: check?)

      assert error == %{account: nil, resource: "manifest", code: :invalid_manifest}
      assert [] == ClaimQueries.lookup([@email], [user.id])
      refute Repo.get(EmailBrandSchema, @project)
    end
  end

  test "rejects account-level email branding and leaves an empty declaration alone", %{path: path} do
    user = insert(:user, email: @email)
    stage(path, %{}, %{@email => %{"branding" => %{"email" => %{"name" => "Private"}}}})

    assert {:error, %Report{ok: false, errors: [%{code: :invalid_manifest}]}} =
             Provisioning.reconcile_branding_file(path, check: false)

    assert [] == ClaimQueries.lookup([@email], [user.id])

    stage(path, %{})

    assert {:ok, %Report{ok: true} = report} =
             Provisioning.reconcile_branding_file(path, check: false)

    assert Enum.sort(Map.keys(report.accounts[@email].resources)) == ["account", "profile"]
    refute Repo.get(EmailBrandSchema, @project)
  end

  test "installs a sanitized inline PNG and matches the original checksum on retry", %{path: path} do
    user = insert(:user, email: @email)
    original = MediaFixtures.read!("gps_portrait.jpg")
    logo = asset(path, "portrait.jpg", original)
    stage(path, %{"name" => "  Studio  ", "logo" => logo, "accent_color" => "#F0A"})

    assert {:ok, %Report{ok: true, changed: true} = preview} =
             Provisioning.reconcile_branding_file(path, check: true)

    assert preview.accounts[@email].resources["email_branding"].status == :would_create
    refute Repo.get(EmailBrandSchema, @project)

    assert {:ok, %Report{ok: true, changed: true} = applied} =
             Provisioning.reconcile_branding_file(path, check: false)

    assert applied.accounts[@email].resources["email_branding"].status == :created
    stored = Repo.get!(EmailBrandSchema, @project)
    assert stored.name == "Studio"
    assert stored.accent_color == "#ff00aa"
    assert stored.logo_sha256 == logo["sha256"]
    assert <<137, "PNG", _rest::binary>> = stored.logo_bytes
    assert MediaFixtures.image_metadata_fields(stored.logo_bytes) == []
    assert {:ok, image} = VipsImage.new_from_buffer(stored.logo_bytes)
    assert VipsImage.height(image) in 1..400
    assert VipsImage.width(image) in 1..400
    assert VipsImage.height(image) > VipsImage.width(image)
    assert EmailBranding.for_organizer(user.id).logo_bytes == stored.logo_bytes

    renamed = asset(path, "reused.jpg", original)
    stage(path, %{"logo" => renamed})

    assert {:ok, %Report{ok: true, changed: false} = retry} =
             Provisioning.reconcile_branding_file(path, check: false)

    assert retry.accounts[@email].resources["email_branding"].status == :unchanged
    assert Repo.get!(EmailBrandSchema, @project) == stored
  end

  test "an identical writer converges and a stale conflicting writer preserves the winner", %{
    path: path
  } do
    owner = insert(:user, email: @email)
    other_owner = insert(:user)

    assert {:ok, _claim} = ClaimQueries.insert(@project, @email, owner.id)
    assert {:ok, _claim} = ClaimQueries.insert(@project, other_owner.email, other_owner.id)

    assert {:ok, winner} = EmailBranding.prepare(@project, %{"name" => "Winner"}, path)
    assert {:ok, conflicting} = EmailBranding.prepare(@project, %{"name" => "Stale"}, path)
    assert {:ok, independent} = EmailBranding.prepare(@project, %{"accent_color" => "#F0A"}, path)

    assert :created = EmailBranding.reconcile(@project, {@email, owner.id}, winner, :apply)
    other = {other_owner.email, other_owner.id}
    assert :unchanged = EmailBranding.reconcile(@project, other, winner, :apply)

    assert {:failed, :concurrent_change} =
             EmailBranding.reconcile(@project, other, conflicting, :apply)

    assert :updated = EmailBranding.reconcile(@project, other, independent, :apply)
    assert %{name: "Winner", accent_color: "#ff00aa"} = Repo.get!(EmailBrandSchema, @project)
  end

  test "requires a committed matching claim before writing the brand", %{path: path} do
    user = insert(:user, email: @email)
    assert {:ok, _claim} = ClaimQueries.insert("other", @email, user.id)
    assert {:ok, plan} = EmailBranding.prepare(@project, %{"name" => "Studio"}, path)

    assert :blocked = EmailBranding.reconcile(@project, nil, plan, :apply)

    assert {:failed, :account_claim_conflict} =
             EmailBranding.reconcile(@project, {@email, user.id}, plan, :apply)

    refute Repo.get(EmailBrandSchema, @project)
    refute EmailBranding.for_organizer(user.id)
  end

  defp stage(path, fields, accounts \\ %{@email => %{}}) do
    File.write!(
      path,
      Jason.encode!(%{
        schema_version: 1,
        project_id: @project,
        accounts: accounts,
        branding: %{email: fields}
      })
    )

    File.chmod!(path, 0o600)
  end

  defp asset(manifest, filename, bytes) do
    path = Path.join(Path.dirname(manifest), filename)
    File.write!(path, bytes)
    File.chmod!(path, 0o600)

    %{
      "file" => filename,
      "sha256" => :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
    }
  end
end
