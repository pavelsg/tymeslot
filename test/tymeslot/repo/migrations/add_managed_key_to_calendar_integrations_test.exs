defmodule Tymeslot.Repo.Migrations.AddManagedKeyToCalendarIntegrationsTest do
  @moduledoc "Checks that the managed CalDAV column and deployed index leave native rows unclaimed."

  use Tymeslot.DataCase, async: false

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarManagedIntegrationQueries
  alias Tymeslot.Test.MigrationRunner

  @moduletag :calendar
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  @version 20_261_220_151_500
  @index "unique_managed_calendar_key_per_user"

  test "adding the key leaves existing active and paused UI calendars unclaimed" do
    owner = insert(:user)
    active = insert(:calendar_integration, user: owner, is_active: true)
    paused = insert(:calendar_integration, user: owner, is_active: false)

    MigrationRunner.rerun!(@version)

    assert Repo.get!(CalendarIntegrationSchema, active.id) == unloaded_user(active)
    assert Repo.get!(CalendarIntegrationSchema, paused.id) == unloaded_user(paused)
  end

  test "the deployed partial index reserves the same key independently for each owner" do
    first = insert(:user)
    second = insert(:user)

    assert [[definition]] =
             Repo.query!("SELECT indexdef FROM pg_indexes WHERE indexname = $1", [@index]).rows

    assert definition =~ "CREATE UNIQUE INDEX"
    assert definition =~ "(user_id, managed_key)"
    assert definition =~ "(managed_key IS NOT NULL)"

    assert {:ok, _row} = insert_managed(first, "work", "first")
    assert {:error, %Changeset{} = duplicate} = insert_managed(first, "work", "other")
    assert {:managed_key, {_message, details}} = List.keyfind(duplicate.errors, :managed_key, 0)
    assert details[:constraint] == :unique
    assert {:ok, _row} = insert_managed(second, "work", "second")
  end

  test "the regular changeset never casts a managed key" do
    calendar = insert(:calendar_integration)

    assert calendar
           |> CalendarIntegrationSchema.changeset(%{name: "Renamed", managed_key: "work"})
           |> Changeset.get_change(:managed_key) == nil
  end

  defp unloaded_user(row), do: Ecto.reset_fields(row, [:user])

  defp insert_managed(owner, key, username) do
    attrs = %{
      user_id: owner.id,
      name: "Managed calendar",
      base_url: "https://calendar.example.com",
      username: username,
      password: "fixture-password",
      provider_account_id: "https://calendar.example.com||#{username}",
      is_active: false
    }

    CalendarManagedIntegrationQueries.insert(attrs, key)
  end
end
