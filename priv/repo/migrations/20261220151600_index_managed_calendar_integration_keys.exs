defmodule Tymeslot.Repo.Migrations.IndexManagedCalendarIntegrationKeys do
  @moduledoc """
  Reserves each provisioned key for one integration per owner.

  The partial index never contains unmanaged rows. Built concurrently so a
  populated installation can still write calendars while it is being built.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true
  @index :unique_managed_calendar_key_per_user

  @doc "Builds the index, replacing an invalid remnant of an interrupted build."
  @spec up() :: term()
  def up do
    if invalid_index?(), do: drop(managed_key_index())
    create_if_not_exists(managed_key_index())
  end

  @doc "Drops the key reservation index without modifying any integrations."
  @spec down() :: term()
  def down, do: drop_if_exists(managed_key_index())

  defp managed_key_index do
    unique_index(:calendar_integrations, [:user_id, :managed_key],
      name: @index,
      where: "managed_key IS NOT NULL",
      concurrently: true
    )
  end

  defp invalid_index? do
    result =
      repo().query!("SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass($1)", [
        Atom.to_string(@index)
      ])

    result.rows == [[false]]
  end
end
