defmodule Tymeslot.Integrations.Calendar.ProvisioningWritesTest do
  @moduledoc "Checks guarded replacement of a managed CalDAV account."

  use Tymeslot.DataCase, async: true

  alias Tymeslot.Integrations.Calendar.{
    CalendarEntry,
    CalendarIntegrationSchema,
    Management,
    ProviderCalendarEventSchema,
    ProvisioningWrites,
    Selection
  }

  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @moduletag :calendar
  @moduletag :integration
  @server "https://calendar.example.com"
  @path "/calendars/work/"
  @original @server <> "||old-login"
  @replacement @server <> "||new-login"

  setup do
    owner = insert(:user)
    insert(:profile, user: owner)

    selected = %CalendarEntry{id: @path, path: @path, selected: true}

    row =
      insert(:calendar_integration,
        user: owner,
        managed_key: "work",
        is_active: false,
        base_url: @server,
        provider_account_id: @original,
        username_encrypted: Encryption.encrypt("old-login"),
        calendar_list: [selected],
        calendar_paths: [@path],
        caldav_sync_tokens: %{@path => "old-token"},
        last_external_sync_at: DateTime.utc_now(:second),
        caldav_sync_tier: 2
      )

    %{row: Repo.get!(CalendarIntegrationSchema, row.id)}
  end

  test "an unused paused account can move without retaining its old events or sync markers",
       %{row: row} do
    event = insert(:provider_calendar_event, calendar_integration: row)

    assert :ok = ProvisioningWrites.validate_account_move(row, @replacement)
    assert {:ok, :updated} = apply_move(row)
    assert Repo.get(ProviderCalendarEventSchema, event.id) == nil

    saved = Repo.reload!(row)
    assert saved.provider_account_id == @replacement
    assert saved.caldav_sync_tokens == %{}
    assert saved.caldav_sync_tier == nil
    assert saved.last_external_sync_at == nil
    assert saved.calendar_paths == [@path]
    assert saved.managed_key == "work"
    refute saved.is_active
  end

  test "active or linked accounts and pending provider writes refuse replacement", %{row: row} do
    active = row |> change(is_active: true) |> Repo.update!()
    assert {:error, :calendar_conflict} = apply_move(active)

    row = active |> change(is_active: false) |> Repo.update!()

    event =
      insert(:provider_calendar_event, calendar_integration: row, sync_state: "locally_modified")

    assert {:error, :calendar_conflict} = apply_move(row)
    assert Repo.get!(ProviderCalendarEventSchema, event.id).sync_state == "locally_modified"

    Repo.delete!(event)
    insert(:meeting, organizer_user_id: row.user_id, calendar_integration_id: row.id)
    assert {:error, :calendar_conflict} = apply_move(row)
    assert Repo.reload!(row).provider_account_id == @original
  end

  test "the proposed account ID must agree with the effective endpoint and username", %{row: row} do
    attrs = %{
      base_url: "https://different.example.com",
      username: "new-login",
      provider_account_id: @original
    }

    assert {:error, :invalid_manifest} =
             ProvisioningWrites.apply(
               row.user_id,
               row.managed_key,
               row,
               @original,
               fn _user -> :ok end,
               fn _current -> {:ok, attrs} end
             )

    assert Repo.reload!(row) == row
  end

  test "a running native sync prevents a replacement", %{row: row} do
    job =
      %{"calendar_integration_id" => row.id}
      |> SyncCalDavCalendarWorker.new()
      |> Oban.insert!()

    job |> change(state: "executing") |> Repo.update!()

    assert {:error, :calendar_conflict} = apply_move(row)
    assert Repo.reload!(row) == row
  end

  test "a UI create cannot duplicate a paused managed account using an equivalent endpoint",
       %{row: row} do
    attrs = %{
      user_id: row.user_id,
      provider: "caldav",
      name: "Another connection to the same calendar",
      base_url: "https://CALENDAR.example.com/remote.php/dav/",
      provider_account_id: "https://CALENDAR.example.com/remote.php/dav/||old-login",
      username: "old-login",
      password: "fixture-password"
    }

    assert {:error, :duplicate_integration} = Management.insert_integration(attrs)
  end

  defp apply_move(row) do
    attrs =
      row.calendar_list
      |> Selection.calendar_list_attrs()
      |> Map.merge(%{provider_account_id: @replacement, username: "new-login"})

    ProvisioningWrites.apply(
      row.user_id,
      row.managed_key,
      row,
      @replacement,
      fn _user -> :ok end,
      fn _current ->
        {:ok, attrs}
      end
    )
  end
end
