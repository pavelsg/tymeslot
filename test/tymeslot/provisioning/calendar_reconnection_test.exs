defmodule Tymeslot.Provisioning.CalendarReconnectionTest do
  @moduledoc "Verifies that dashboard account changes preserve managed CalDAV identity and state boundaries."

  use Tymeslot.DataCase, async: true

  import Mox

  alias Tymeslot.HTTPClientMock

  alias Tymeslot.Integrations.Calendar.{
    CalendarEntry,
    CalendarIntegrationQueries,
    Management,
    ProviderCalendarEventSchema,
    Reconnection
  }

  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.Report
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @moduletag :integration
  @moduletag :calendar
  @moduletag :tmp_dir

  @base_url "https://caldav.example.com"
  @other_url "https://new-calendar.example.com"
  @login "calendar-login@example.com"
  @other "calendar-other@example.com"
  @password "calendar-secret-canary"
  @other_password "calendar-other-secret-canary"
  @writable "/calendars/owner/bookings/"

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    observer = self()

    stub(HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      send(observer, :unexpected_provider_contact)
      {:ok, %Req.Response{status: 401}}
    end)

    %{path: Path.join(dir, "project.json"), owner: insert(:user)}
  end

  test "after a dashboard account replacement provisioning uses the new binding and guards the old one",
       %{path: path, owner: owner} do
    original = managed_with_sync_state(path, owner)
    event = insert(:provider_calendar_event, calendar_integration: original, provider: "caldav")
    payload = reconnect_payload(original, @other_url, @other)
    options = [session_token: recent_session_token(owner.id)]
    selection = %{payload: payload, selected_paths: [@writable]}

    assert {:error, :calendar_conflict} =
             Reconnection.reconnect(original, %{"url" => @other_url, "username" => @other},
               discover: fn _provider, _url, _username, _password ->
                 flunk("guarded reconnect contacted provider")
               end
             )

    assert {:error, :calendar_conflict} =
             Reconnection.finalise_for_user(owner.id, original.id, selection, options)

    assert Repo.get!(ProviderCalendarEventSchema, event.id)
    assert [^original] = rows(owner)

    assert {:ok, _paused} = Management.pause_integration(original)

    assert {:ok, replaced} =
             Reconnection.finalise_for_user(owner.id, original.id, selection, options)

    assert replaced.provider_account_id == @other_url <> "||" <> @other
    assert replaced.base_url == @other_url
    refute replaced.is_active
    assert_clean_provider_state(replaced, event)

    stage(path, owner, %{"work" => %{}})
    assert %Report{ok: true, changed: false} = reconcile(path, false)

    stage(path, owner, %{"work" => %{"enabled" => true}})
    assert %Report{ok: true} = reconcile(path, false)

    stage(path, owner, %{"work" => calendars()})
    assert_calendar_conflict(path, owner, true)
    assert_calendar_conflict(path, owner, false)
    refute_received :unexpected_provider_contact

    stage(path, owner, %{"work" => %{"name" => "Same new account"}})
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    assert [%{provider_account_id: id}] = rows(owner)
    assert id == @other_url <> "||" <> @other
    refute_received :unexpected_provider_contact
  end

  test "a stale binding refuses reconciliation and only an idle dashboard reconnect can repair it",
       %{path: path, owner: owner} do
    original = managed_with_sync_state(path, owner)
    event = insert(:provider_calendar_event, calendar_integration: original, provider: "caldav")

    stale =
      original
      |> change(base_url: @other_url, username_encrypted: Encryption.encrypt(@other))
      |> Repo.update!()

    stage(path, owner, %{"work" => Map.put(calendars(), "name", "Old declaration")})
    assert_calendar_conflict(path, owner, true)
    assert_calendar_conflict(path, owner, false)
    refute_received :unexpected_provider_contact
    assert rows(owner) == [stale]
    assert Repo.get!(ProviderCalendarEventSchema, event.id)

    assert {:ok, paused} = Management.pause_integration(stale)
    stage(path, owner, %{"work" => %{}})
    assert_calendar_conflict(path, owner, false)

    payload = reconnect_payload(paused, @other_url, @other)

    pending =
      insert(:provider_calendar_event,
        calendar_integration: paused,
        sync_state: "locally_modified"
      )

    assert {:error, :calendar_conflict} =
             Reconnection.finalise_account_change(paused, payload, [@writable])

    Repo.delete!(pending)

    meeting_type = insert(:meeting_type, user: owner, calendar_integration_id: paused.id)

    assert {:error, :calendar_conflict} =
             Reconnection.finalise_account_change(paused, payload, [@writable])

    Repo.delete!(meeting_type)

    job = Oban.insert!(SyncCalDavCalendarWorker.new(%{"calendar_integration_id" => paused.id}))
    job = job |> change(state: "executing") |> Repo.update!()

    assert {:error, :calendar_conflict} =
             Reconnection.finalise_account_change(paused, payload, [@writable])

    Repo.delete!(job)
    assert Repo.get!(ProviderCalendarEventSchema, event.id)
    assert Repo.reload!(paused).provider_account_id == original.provider_account_id

    assert {:ok, repaired} = Reconnection.finalise_account_change(paused, payload, [@writable])
    assert repaired.provider_account_id == @other_url <> "||" <> @other
    assert_clean_provider_state(repaired, event)
    assert %Report{ok: true, changed: false} = reconcile(path, false)
    refute_received :unexpected_provider_contact
  end

  defp managed_with_sync_state(path, owner) do
    stage(path, owner, %{})
    assert %Report{ok: true} = reconcile(path, false)
    now = DateTime.utc_now(:second)

    Repo.reload!(
      insert(:calendar_integration,
        user: owner,
        managed_key: "work",
        base_url: @base_url,
        provider_account_id: @base_url <> "||" <> @login,
        username_encrypted: Encryption.encrypt(@login),
        password_encrypted: Encryption.encrypt(@password),
        calendar_paths: [@writable],
        calendar_list: [%CalendarEntry{id: @writable, path: @writable, selected: true}],
        caldav_sync_tokens: %{@writable => "old-token"},
        caldav_sync_tier: 2,
        last_external_sync_at: now,
        last_full_sync_at: now
      )
    )
  end

  defp reconnect_payload(stored, url, username) do
    %{
      credentials: %{url: url, username: username, password: @other_password},
      calendars: stored.calendar_list
    }
  end

  defp assert_calendar_conflict(path, owner, check?) do
    assert {:error, %Report{ok: false, changed: false} = refused} =
             Provisioning.reconcile_calendars_file(path, check: check?)

    assert %{account: owner.email, resource: "calendars.work", code: :calendar_conflict} in refused.errors
  end

  defp assert_clean_provider_state(row, event) do
    assert Repo.get(ProviderCalendarEventSchema, event.id) == nil
    assert row.caldav_sync_tokens == %{}
    assert row.caldav_sync_tier == nil
    assert row.last_external_sync_at == nil
    assert row.last_full_sync_at == nil
  end

  defp calendars do
    %{"base_url" => @base_url, "username" => @login, "password" => @password}
  end

  defp stage(path, owner, calendars) do
    document = %{
      schema_version: 1,
      project_id: "studio",
      accounts: %{owner.email => %{"calendars" => calendars}}
    }

    File.write!(path, Jason.encode!(document))
    File.chmod!(path, 0o600)
  end

  defp reconcile(path, check?) do
    assert {:ok, report} = Provisioning.reconcile_calendars_file(path, check: check?)
    report
  end

  defp rows(owner), do: CalendarIntegrationQueries.list_all_for_user_encrypted(owner.id)
end
