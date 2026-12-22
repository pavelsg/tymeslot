defmodule Tymeslot.Repo.Migrations.CreateProvisioningEmailBrandsTest do
  @moduledoc "Verifies the project email branding migration against a database with existing claims."

  use Tymeslot.DataCase, async: false

  alias Tymeslot.Provisioning.{ClaimQueries, EmailBranding, EmailBrandSchema}
  alias Tymeslot.Test.MigrationRunner

  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  @version 20_261_220_151_700

  test "the migration keeps existing claims and adds no default overrides" do
    user = insert(:user)
    assert {:ok, claim} = ClaimQueries.insert("studio", user.email, user.id)

    MigrationRunner.rerun!(@version)

    assert ClaimQueries.lookup([user.email], [user.id]) == [claim]
    refute EmailBranding.for_organizer(user.id)
    assert Repo.aggregate(EmailBrandSchema, :count) == 0
  end

  test "enforces one brand per project and atomic logo metadata" do
    row = %{project_id: "studio", inserted_at: DateTime.utc_now(), updated_at: DateTime.utc_now()}

    # These writes run in the test sandbox to exercise the actual constraints.
    # excellent_migrations:safety-assured-for-next-line operation_insert
    assert {1, _rows} = Repo.insert_all(EmailBrandSchema, [row])

    opts = [conflict_target: [:project_id], on_conflict: :nothing]
    # excellent_migrations:safety-assured-for-next-line operation_insert
    assert {0, _rows} = Repo.insert_all(EmailBrandSchema, [row], opts)

    missing_bytes =
      %EmailBrandSchema{project_id: "other"}
      |> change(logo_sha256: String.duplicate("a", 64))
      |> check_constraint(:logo_bytes, name: :provisioning_email_brands_logo_pair)

    # excellent_migrations:safety-assured-for-next-line operation_insert
    assert {:error, failed} = Repo.insert(missing_bytes, mode: :savepoint)
    assert errors_on(failed) == %{logo_bytes: ["is invalid"]}
  end
end
