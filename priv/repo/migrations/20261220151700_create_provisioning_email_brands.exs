defmodule Tymeslot.Repo.Migrations.CreateProvisioningEmailBrands do
  @moduledoc "Stores one set of booking email overrides per provisioning project."

  use Ecto.Migration

  # Constraints are installed on the new, empty table.
  # excellent_migrations:safety-assured-for-this-file check_constraint_added

  @doc "Creates the project brand table without changing existing email defaults."
  def change do
    create table(:provisioning_email_brands, primary_key: false) do
      add(:project_id, :string, size: 20, primary_key: true)
      add(:name, :string, size: 60)
      add(:accent_color, :string, size: 7)
      add(:logo_sha256, :string, size: 64)
      add(:logo_bytes, :binary)

      timestamps(type: :utc_datetime_usec)
    end

    create(
      constraint(:provisioning_email_brands, :provisioning_email_brands_project_id_format,
        check: "project_id ~ '^[a-z][a-z0-9-]{0,19}$'"
      )
    )

    create(
      constraint(:provisioning_email_brands, :provisioning_email_brands_logo_pair,
        check: """
        (logo_bytes IS NULL AND logo_sha256 IS NULL) OR
        (logo_bytes IS NOT NULL AND logo_sha256 IS NOT NULL AND
         logo_sha256 ~ '^[0-9a-f]{64}$' AND octet_length(logo_bytes) BETWEEN 1 AND 1048576)
        """
      )
    )
  end
end
