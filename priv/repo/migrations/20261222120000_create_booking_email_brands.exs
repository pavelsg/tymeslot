defmodule Tymeslot.Repo.Migrations.CreateBookingEmailBrands do
  @moduledoc "Stores optional booking email overrides owned by the organizer."

  use Ecto.Migration

  # Constraints are installed on the new, empty table.
  # excellent_migrations:safety-assured-for-this-file column_reference_added
  # excellent_migrations:safety-assured-for-this-file check_constraint_added

  @doc "Adds an owned settings table without changing existing email defaults."
  def change do
    create table(:booking_email_brands, primary_key: false) do
      add(:user_id, references(:users, on_delete: :delete_all), primary_key: true)
      add(:name, :string, size: 60)
      add(:accent_color, :string, size: 7)
      add(:logo_bytes, :binary)

      timestamps(type: :utc_datetime_usec)
    end

    create(
      constraint(:booking_email_brands, :booking_email_brands_logo_size,
        check: "octet_length(logo_bytes) BETWEEN 1 AND 1048576"
      )
    )
  end
end
