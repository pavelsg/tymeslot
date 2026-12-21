defmodule Tymeslot.Provisioning.SubscriptionLifecycleTest do
  @moduledoc "Exercises managed read-only iCalendar feeds through the provisioning manifest."

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  import ExUnit.CaptureLog
  import Mox

  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Ics.Subscription
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.Runtime.EventFetcher
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.Report
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  @moduletag :integration
  @moduletag :calendar
  @moduletag :tmp_dir
  @moduletag sync: [:app_env, :logger]

  @personal_feed "https://feeds.example.com/secret-personal/basic.ics?token=personal-canary"
  @team_feed "https://feeds.example.com/secret-team/basic.ics?token=team-canary"
  @rotated_feed "https://feeds.example.com/secret-rotated/basic.ics?token=rotated-canary"

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{path: Path.join(dir, "project.json"), owner: insert(:user)}
  end

  test "multiple event feeds block availability and cannot receive bookings",
       %{path: path, owner: owner} do
    serve_feeds(%{@personal_feed => feed(9), @team_feed => feed(11)})

    stage(path, owner, %{
      "personal" => subscription(@personal_feed),
      "team" => subscription(@team_feed, "Team calendar")
    })

    assert %Report{ok: true, changed: true} = check = no_writes(fn -> reconcile(path, true) end)

    assert resource(check, owner, "calendars.personal") == %{
             status: :would_create,
             verification: :deferred
           }

    refute_received {:feed_request, _url}

    assert %Report{ok: true, changed: true} = report = reconcile(path, false)
    assert resource(report, owner, "calendars.personal") == %{status: :created}
    assert resource(report, owner, "calendars.team") == %{status: :created}
    assert_received {:feed_request, @personal_feed}
    assert_received {:feed_request, @team_feed}

    saved = Map.new(rows(owner), &{&1.managed_key, &1})
    assert BookingIntegrationResolver.resolve(owner.id) == nil

    # Each row stores only the publisher's origin in plaintext and uses the
    # same background worker as a dashboard-created subscription.
    for {key, url} <- [{"personal", @personal_feed}, {"team", @team_feed}] do
      assert %{
               provider: "ics_url",
               base_url: "https://feeds.example.com",
               subscription_url: nil,
               default_booking_calendar_id: nil,
               calendar_list: [%{read_only: true, blocks_availability: true}]
             } = row = saved[key]

      assert {:ok, ^url} = Encryption.decrypt_with_status(row.subscription_url_encrypted)
      assert %{id: integration_id} = row

      assert_enqueued(
        worker: SyncIcsCalendarWorker,
        args: %{"calendar_integration_id" => integration_id}
      )

      assert :ok =
               perform_job(SyncIcsCalendarWorker, %{"calendar_integration_id" => integration_id})

      assert_received {:feed_request, ^url}
    end

    today = Date.utc_today()

    assert {:ok, events} =
             EventFetcher.get_events_for_range_fresh(owner.id, today, Date.add(today, 1))

    assert Enum.sort(for %{uid: "feed-" <> _rest, start_time: start} <- events, do: start.hour) ==
             [9, 11]

    for check? <- [true, false] do
      assert %Report{ok: true, changed: false} =
               repeated = no_writes(fn -> reconcile(path, check?) end)

      assert resource(repeated, owner, "calendars.personal") == %{status: :unchanged}
      assert resource(repeated, owner, "calendars.team") == %{status: :unchanged}
    end

    refute_received {:feed_request, _url}
  end

  test "duplicate subscriptions and invalid declarations fail before fetching",
       %{path: path, owner: owner} do
    serve_feeds(%{@personal_feed => feed(9)})

    for declarations <- [
          %{
            "personal" => subscription(@personal_feed),
            "duplicate" => subscription(@personal_feed)
          },
          %{"personal" => Map.put(subscription(@personal_feed), "enabled", "true")},
          %{"personal" => Map.put(subscription(@personal_feed), "url", @personal_feed)}
        ] do
      stage(path, owner, declarations)

      for check? <- [true, false] do
        assert %Report{ok: false, changed: false} = no_writes(fn -> reconcile(path, check?) end)
      end
    end

    assert rows(owner) == []
    refute_received {:feed_request, _url}
  end

  test "failed feeds report a partial apply and retry without leaking URL tokens",
       %{path: path, owner: owner} do
    serve_feeds(%{@personal_feed => feed(9), @team_feed => :unavailable})

    stage(path, owner, %{
      "personal" => subscription(@personal_feed),
      "team" => subscription(@team_feed)
    })

    log =
      capture_log(fn ->
        assert %Report{ok: false, changed: true} = report = reconcile(path, false)
        assert resource(report, owner, "calendars.personal") == %{status: :created}
        assert resource(report, owner, "calendars.team") == %{status: :failed}
        assert [%{resource: "calendars.team", code: :calendar_test_failed}] = report.errors
        refute Report.encode(report) =~ "team-canary"
      end)

    refute log =~ "secret-team"
    refute log =~ "team-canary"
    assert_received {:feed_request, @personal_feed}
    assert_received {:feed_request, @team_feed}
    serve_feeds(%{@team_feed => feed(11)})

    assert %Report{ok: true, changed: true} = report = reconcile(path, false)
    assert resource(report, owner, "calendars.personal") == %{status: :unchanged}
    assert resource(report, owner, "calendars.team") == %{status: :created}
    refute_received {:feed_request, @personal_feed}
  end

  test "an existing paused dashboard subscription reserves its URL", %{path: path, owner: owner} do
    native =
      insert(:calendar_integration,
        user: owner,
        provider: "ics_url",
        provider_account_id: Subscription.account_id(@personal_feed),
        subscription_url_encrypted: Encryption.encrypt(@personal_feed),
        is_active: false
      )

    stage(path, owner, %{"personal" => subscription(@personal_feed)})

    for mode <- [true, false] do
      assert %Report{ok: false, changed: false} =
               refused = no_writes(fn -> reconcile(path, mode) end)

      assert %{account: owner.email, resource: "calendars.personal", code: :calendar_conflict} in refused.errors
    end

    assert [%{id: id, managed_key: nil, is_active: false}] = rows(owner)
    assert id == native.id
  end

  test "free/busy-only feeds fail verification instead of silently blocking nothing", %{
    path: path,
    owner: owner
  } do
    body =
      "BEGIN:VCALENDAR\nBEGIN:VFREEBUSY\nFREEBUSY:20261221T090000Z/PT1H\nEND:VFREEBUSY\nEND:VCALENDAR"

    serve_feeds(%{@personal_feed => body})
    stage(path, owner, %{"personal" => subscription(@personal_feed)})

    assert %Report{ok: false, errors: [%{code: :calendar_test_failed}]} = reconcile(path, false)
    assert rows(owner) == []
  end

  test "rotating a feed requires a pause and drops cached intervals from the prior URL",
       %{path: path, owner: owner} do
    serve_feeds(%{@personal_feed => feed(9), @rotated_feed => feed(11)})
    stage(path, owner, %{"personal" => subscription(@personal_feed)})
    assert %Report{ok: true} = reconcile(path, false)
    assert [%{id: id}] = rows(owner)
    assert :ok = perform_job(SyncIcsCalendarWorker, %{"calendar_integration_id" => id})

    assert {:ok, _override} =
             BookabilityOverrideQueries.upsert(owner.id, id, "feed-9@example.com", false)

    assert_received {:feed_request, @personal_feed}
    assert_received {:feed_request, @personal_feed}

    stage(path, owner, %{"personal" => subscription(@rotated_feed)})
    assert %Report{ok: false} = no_writes(fn -> reconcile(path, false) end)
    refute_received {:feed_request, @rotated_feed}

    stage(path, owner, %{"personal" => %{"enabled" => false}})
    assert %Report{ok: true} = reconcile(path, false)
    stage(path, owner, %{"personal" => subscription(@rotated_feed)})
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    assert_received {:feed_request, @rotated_feed}
    assert [%{id: ^id, is_active: true, last_full_sync_at: nil}] = rows(owner)
    assert BookabilityOverrideQueries.list_for_user(owner.id) == []
    today = Date.utc_today()

    assert {:ok, []} =
             EventFetcher.get_events_for_range_fresh(owner.id, today, Date.add(today, 1))
  end

  defp subscription(url, name \\ "Personal calendar") do
    %{"provider" => "ics_url", "name" => name, "subscription_url" => url, "enabled" => true}
  end

  defp serve_feeds(responses) do
    observer = self()

    stub(HTTPClientMock, :get, fn url, _headers, opts ->
      assert opts[:ssrf_protect]
      send(observer, {:feed_request, url})

      case Map.fetch!(responses, url) do
        :unavailable -> {:ok, %Req.Response{status: 503}}
        body -> {:ok, %Req.Response{status: 200, body: body}}
      end
    end)
  end

  defp feed(hour) do
    # Sync retains the booking window, so fixture dates follow the test clock.
    day = Calendar.strftime(Date.utc_today(), "%Y%m%d")
    start_hour = String.pad_leading(Integer.to_string(hour), 2, "0")
    end_hour = String.pad_leading(Integer.to_string(hour + 1), 2, "0")

    """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:feed-#{hour}@example.com
    DTSTART:#{day}T#{start_hour}0000Z
    DTEND:#{day}T#{end_hour}0000Z
    SUMMARY:Busy
    END:VEVENT
    END:VCALENDAR
    """
  end

  defp stage(path, owner, calendars) do
    declaration = %{"calendars" => calendars}

    File.write!(
      path,
      Jason.encode!(%{
        schema_version: 1,
        project_id: "studio",
        accounts: %{owner.email => declaration}
      })
    )

    File.chmod!(path, 0o600)
  end

  defp reconcile(path, check?) do
    assert {status, %Report{} = report} =
             Provisioning.reconcile_calendars_file(path, check: check?)

    assert status in [:ok, :error]
    report
  end

  defp resource(report, owner, key), do: report.accounts[owner.email].resources[key]
  defp rows(owner), do: CalendarIntegrationQueries.list_all_for_user_encrypted(owner.id)

  defp no_writes(fun) do
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:tymeslot, :repo, :query],
        &__MODULE__.observe_query/4,
        {self(), ref}
      )

    try do
      result = fun.()
      refute_received {^ref, :write}
      result
    after
      :telemetry.detach(ref)
    end
  end

  @doc false
  @spec observe_query(term(), map(), map(), {pid(), reference()}) :: :ok
  def observe_query(_event, _time, %{query: query}, {pid, ref}) do
    if self() == pid and String.starts_with?(query, ["INSERT", "UPDATE", "DELETE"]) do
      send(pid, {ref, :write})
    end

    :ok
  end
end
