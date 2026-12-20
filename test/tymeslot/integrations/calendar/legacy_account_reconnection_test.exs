defmodule Tymeslot.Integrations.Calendar.LegacyAccountReconnectionTest do
  @moduledoc """
  Exercises password rotation for rows produced by the CalDAV account-ID
  backfill, with encrypted credentials and real booking references.
  """

  use Tymeslot.DataCase, async: false

  import Mox

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.HTTPClientMock

  alias Tymeslot.Integrations.Calendar.{
    CalendarEntry,
    CalendarIntegrationSchema,
    Creation,
    ManagedAccount,
    Management,
    Reconnection
  }

  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.MigrationRunner

  @moduletag :calendar
  @moduletag :integration
  @moduletag sync: :migrations

  @original 20_260_323_000_001
  @backfill 20_260_329_000_001
  @before_account_ids ~U[2026-03-22 12:00:00Z]
  @account_ids_added ~N[2026-03-25 12:00:00]
  @endpoint "https://legacy-dav.example.com"
  @bookings "/calendars/host/bookings/"
  @personal "/calendars/host/personal/"
  @old_password "fixture-old-password"
  @new_password "fixture-rotated-password"

  setup do
    owner = insert(:user)
    now = DateTime.utc_now(:second)

    # Recreate an upgrade from a release before native account IDs. The
    # repair migration ran later on deployments with unbackfilled rows.
    Repo.query!("UPDATE schema_migrations SET inserted_at = $1 WHERE version = $2", [
      @account_ids_added,
      @original
    ])

    # The migration's null guard only allows one active row before backfill.
    first = insert_legacy(owner, "legacy-owner", now, true)
    second = insert_legacy(owner, "legacy-other", now, false)
    MigrationRunner.replay!(@backfill)
    first = Repo.reload!(first)
    second = Repo.reload!(second)
    assert first.provider_account_id == @endpoint
    assert second.provider_account_id == @endpoint <> "||" <> Integer.to_string(second.id)

    observer = self()

    stub(HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      send(observer, :unexpected_provider_contact)
      {:ok, %Req.Response{status: 401}}
    end)

    %{owner: owner, legacy: [{first, "legacy-owner"}, {second, "legacy-other"}]}
  end

  test "same endpoint and login can rotate a password for either backfill format", context do
    for {stored, login} <- context.legacy do
      event =
        insert(:provider_calendar_event,
          calendar_integration: stored,
          provider: "caldav",
          provider_calendar_id: @bookings,
          sync_state: "locally_modified"
        )

      meeting =
        insert(:meeting,
          organizer_user: context.owner,
          calendar_integration_id: stored.id,
          calendar_path: @bookings,
          start_time: DateTime.add(stored.last_full_sync_at, stored.id, :minute),
          end_time: DateTime.add(stored.last_full_sync_at, stored.id + 30, :minute)
        )

      type =
        insert(:meeting_type,
          user: context.owner,
          calendar_integration_id: stored.id,
          target_calendar_id: @bookings
        )

      params = reconnect_params(@endpoint, login)

      assert {:ok, :needs_calendar_selection, payload} =
               Reconnection.reconnect(stored, params, discover: &discover(stored, &1, &2, &3, &4))

      assert {:ok, saved} =
               Reconnection.finalise_for_user(
                 context.owner.id,
                 stored.id,
                 %{payload: payload, selected_paths: Reconnection.selected_paths(stored)},
                 session_token: recent_session_token(context.owner.id)
               )

      assert saved.id == stored.id
      assert saved.provider_account_id == @endpoint <> "||" <> login
      assert saved.calendar_list == stored.calendar_list
      assert saved.calendar_paths == stored.calendar_paths
      assert saved.default_booking_calendar_id == @bookings
      assert saved.caldav_sync_tokens == stored.caldav_sync_tokens
      assert saved.caldav_sync_tier == stored.caldav_sync_tier
      assert saved.last_external_sync_at == stored.last_external_sync_at
      assert saved.last_full_sync_at == stored.last_full_sync_at
      assert saved.verify_ssl == stored.verify_ssl
      assert saved.colour == stored.colour
      assert saved.is_active == stored.is_active
      refute saved.needs_reauth

      assert %{calendar_integration_id: integration_id, calendar_path: @bookings} =
               Repo.reload!(meeting)

      assert integration_id == saved.id
      assert %{calendar_integration_id: id, target_calendar_id: @bookings} = Repo.reload!(type)
      assert id == saved.id

      assert %{sync_state: "locally_modified", calendar_integration_id: ^id} =
               Repo.reload!(event)

      assert {:ok, @new_password} = Encryption.decrypt_with_status(saved.password_encrypted)
    end

    refute_received :unexpected_provider_contact
  end

  test "an endpoint or login change still runs the replacement guards before discovery",
       %{owner: owner, legacy: [{stored, login} | _other]} do
    meeting_type = insert(:meeting_type, user: owner, calendar_integration_id: stored.id)
    event = insert(:provider_calendar_event, calendar_integration: stored, provider: "caldav")

    for {endpoint, candidate_login} <- [
          {"https://different-dav.example.com", login},
          {@endpoint, "different-login"}
        ] do
      params = reconnect_params(endpoint, candidate_login)

      assert {:error, :calendar_conflict} =
               Reconnection.reconnect(stored, params,
                 discover: fn _provider, _endpoint, _login, _password ->
                   flunk("replacement guard allowed provider contact")
                 end
               )

      assert {:error, :calendar_conflict} =
               Reconnection.finalise_account_change(
                 stored,
                 payload(stored, endpoint, candidate_login),
                 [@bookings]
               )

      assert Repo.reload!(stored) == stored
      assert Repo.reload!(meeting_type).calendar_integration_id == stored.id
      assert Repo.reload!(event).calendar_integration_id == stored.id
    end
  end

  test "replacing an idle legacy account clears the previous account's provider state",
       %{legacy: [{stored, _login} | _other]} do
    event = insert(:provider_calendar_event, calendar_integration: stored, provider: "caldav")
    replacement = "replacement-login"

    assert {:ok, updated} =
             Reconnection.finalise_account_change(
               stored,
               payload(stored, @endpoint, replacement),
               [@bookings]
             )

    assert updated.id == stored.id
    assert updated.provider_account_id == @endpoint <> "||" <> replacement
    assert updated.calendar_paths == [@bookings]
    assert updated.caldav_sync_tokens == %{}
    assert updated.caldav_sync_tier == nil
    assert updated.last_external_sync_at == nil
    assert updated.last_full_sync_at == nil
    assert Repo.reload(event) == nil
  end

  test "a duplicate canonical account blocks a legacy reconnect without modifying either row",
       %{owner: owner, legacy: [{stored, login} | _other]} do
    competing =
      insert(:calendar_integration,
        user: owner,
        base_url: @endpoint,
        username_encrypted: stored.username_encrypted,
        provider_account_id: @endpoint <> "||" <> login,
        is_active: false
      )

    assert {:error, :calendar_conflict} =
             Reconnection.finalise_account_change(stored, payload(stored, @endpoint, login), [
               @bookings
             ])

    assert Repo.reload!(stored) == stored
    assert Repo.reload!(competing).provider_account_id == competing.provider_account_id
  end

  test "a paused backfilled row prevents a new CalDAV integration for the same login",
       %{owner: owner, legacy: [_first, {paused, login}]} do
    attrs = %{
      user_id: owner.id,
      provider: "caldav",
      base_url: @endpoint,
      provider_account_id: @endpoint <> "||" <> login,
      username: login,
      password: @new_password,
      name: "Duplicate"
    }

    assert {:error, :duplicate_integration} = Management.insert_integration(attrs)

    assert {:error, :duplicate_integration} =
             Creation.create_with_validation(
               owner.id,
               Map.merge(reconnect_params(@endpoint, login), %{
                 "provider" => "caldav",
                 "name" => "Duplicate"
               }),
               session_token: recent_session_token(owner.id)
             )

    assert Repo.reload!(paused) == paused
    refute_received :unexpected_provider_contact
  end

  test "only an old unmanaged row can interpret its own ID suffix as a backfill",
       %{legacy: [_first, {stored, login}]} do
    actual = @endpoint <> "||" <> login

    assert :backfilled_account == ManagedAccount.reconnect_kind(stored, actual)

    at_migration = DateTime.from_naive!(@account_ids_added, "Etc/UTC")

    assert :replacement ==
             ManagedAccount.reconnect_kind(%{stored | inserted_at: at_migration}, actual)

    # A numeric ID that equals the stored login is a native binding.
    numeric = Integer.to_string(stored.id)
    matching = %{stored | username_encrypted: Encryption.encrypt(numeric)}
    assert :same_account == ManagedAccount.reconnect_kind(matching, stored.provider_account_id)
    assert :replacement == ManagedAccount.reconnect_kind(matching, actual)

    too_new = ~U[2026-03-26 12:00:00Z]
    modern = update!(stored, inserted_at: too_new)
    assert :replacement == ManagedAccount.reconnect_kind(modern, actual)
    assert_blocked_reconnect(modern, login)

    managed = update!(modern, inserted_at: @before_account_ids, managed_key: "work")
    assert :replacement == ManagedAccount.reconnect_kind(managed, actual)
    refute ManagedAccount.consistent?(managed)
    assert_blocked_reconnect(managed, login)

    # A numeric suffix that does not match the row ID was never a
    # backfill marker for this row, even on an old installation.
    different = @endpoint <> "||" <> Integer.to_string(stored.id + 100)
    stale = update!(managed, managed_key: nil, provider_account_id: different)
    assert :replacement == ManagedAccount.reconnect_kind(stale, actual)
    assert_blocked_reconnect(stale, login)
  end

  test "a mismatched legacy URL or unreadable login cannot prove the connection is unchanged",
       %{legacy: [{stored, login} | _other]} do
    broken =
      update!(stored, provider_account_id: "https://previous-dav.example.com")

    assert_blocked_reconnect(broken, login)

    unreadable =
      update!(broken,
        provider_account_id: @endpoint,
        username_encrypted: "unreadable-fixture"
      )

    assert_blocked_reconnect(unreadable, login)
  end

  defp assert_blocked_reconnect(row, login) do
    insert(:meeting_type,
      user: Repo.get!(UserSchema, row.user_id),
      calendar_integration_id: row.id
    )

    assert {:error, :calendar_conflict} =
             Reconnection.finalise_account_change(row, payload(row, @endpoint, login), [@bookings])
  end

  defp update!(%CalendarIntegrationSchema{} = row, fields) do
    row |> change(fields) |> Repo.update!() |> Repo.reload!()
  end

  defp insert_legacy(owner, login, now, active?) do
    insert(:calendar_integration,
      user: owner,
      provider_account_id: nil,
      base_url: @endpoint,
      username_encrypted: Encryption.encrypt(login),
      password_encrypted: Encryption.encrypt(@old_password),
      calendar_paths: [@bookings, @personal],
      calendar_list: [
        %CalendarEntry{id: @bookings, path: @bookings, selected: true},
        %CalendarEntry{id: @personal, path: @personal, selected: true, blocks_availability: false}
      ],
      default_booking_calendar_id: @bookings,
      verify_ssl: false,
      colour: "sky",
      needs_reauth: true,
      sync_error: "Fixture rejected credentials",
      caldav_sync_tokens: %{@bookings => "booking-token", @personal => "personal-token"},
      caldav_sync_tier: 2,
      last_external_sync_at: now,
      last_full_sync_at: now,
      is_active: active?,
      inserted_at: @before_account_ids
    )
  end

  defp reconnect_params(endpoint, login) do
    %{"url" => endpoint, "username" => login, "password" => @new_password}
  end

  defp discover(stored, "caldav", endpoint, login, @new_password) do
    assert endpoint == @endpoint

    %{calendars: calendars, credentials: credentials} = payload(stored, endpoint, login)
    {:ok, %{calendars: calendars, discovery_credentials: credentials}}
  end

  defp payload(stored, endpoint, login) do
    %{
      calendars: stored.calendar_list,
      credentials: %{url: endpoint, username: login, password: @new_password}
    }
  end
end
