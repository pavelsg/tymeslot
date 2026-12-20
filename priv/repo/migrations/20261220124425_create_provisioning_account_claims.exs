defmodule Tymeslot.Repo.Migrations.CreateProvisioningAccountClaims do
  @moduledoc "Reserves each declared address for its project and original native user."

  use Ecto.Migration

  # Constraints and indexes are installed on the new, empty table.
  # excellent_migrations:safety-assured-for-this-file column_reference_added
  # excellent_migrations:safety-assured-for-this-file index_not_concurrently
  # excellent_migrations:safety-assured-for-this-file check_constraint_added

  @doc "Creates the claims table without assigning any existing users to projects."
  def change do
    create table(:provisioning_account_claims) do
      add(:project_id, :string, size: 20, null: false)
      add(:email, :string, null: false)
      add(:user_id, references(:users, on_delete: :nilify_all))

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:provisioning_account_claims, [:email]))
    create(unique_index(:provisioning_account_claims, [:user_id]))

    create(
      constraint(:provisioning_account_claims, :provisioning_account_claims_project_id_format,
        check: "project_id ~ '^[a-z][a-z0-9-]{0,19}$'"
      )
    )

    create(
      constraint(:provisioning_account_claims, :provisioning_account_claims_email_normalized,
        check: "email <> '' AND email = lower(btrim(email))"
      )
    )
  end
end
