defmodule Tymeslot.Provisioning.CalendarReauthenticationTest do
  @moduledoc "Exercises the RPC's handling of a stored CalDAV reauthentication flag."
  use Tymeslot.DataCase, async: true

  import Mox

  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.{CalendarLifecycle, Manifest, Preflight, Report}
  alias Tymeslot.Test.CalDAVAccountStub

  @moduletag :integration
  @moduletag :calendar
  @moduletag :tmp_dir

  @login "calendar-reauth@example.com"
  @other "other-calendar@example.com"
  @password "calendar-reauth-fixture"
  @other_password "rotated-calendar-fixture"
  @writable "/calendars/owner/bookings/"
  @busy "/calendars/owner/busy/"

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{path: Path.join(dir, "project.json"), owner: insert(:user)}
  end

  test "an active calendar flagged for reauth fails in both modes without probing or changing the row",
       %{path: path, owner: owner} do
    flagged = provision_flagged_calendar(path, owner)
    assert BookingIntegrationResolver.resolve(owner.id) == nil

    for declaration <- [
          calendars(),
          %{},
          %{"name" => "Other label"},
          %{"calendar_paths" => [@writable]}
        ],
        check? <- [true, false] do
      stage(path, owner, %{"work" => declaration})

      assert %Report{ok: false, changed: false, changes_may_have_occurred: false} =
               report = reconcile(path, check?)

      assert_reauth_failure(report, owner)
      assert rows(owner) == [flagged]
      assert drain_requests() == []
    end
  end

  test "an independent calendar still applies when another calendar needs reauth",
       %{path: path, owner: owner} do
    serve_dav()
    stage(path, owner, %{"work" => calendars(), "other" => %{calendars() | "username" => @other}})
    assert %Report{ok: true} = reconcile(path, false)
    assert drain_requests() != []
    work = Enum.find(rows(owner), &(&1.managed_key == "work"))

    assert {:ok, _flagged, true} =
             CalendarIntegrationQueries.flag_needs_reauth(work, "Login expired")

    stage(path, owner, %{"work" => %{}, "other" => %{"name" => "Independent edit"}})

    for {check?, status} <- [{true, :would_update}, {false, :updated}] do
      assert %Report{ok: false, changed: true} = report = reconcile(path, check?)
      assert_reauth_failure(report, owner)
      assert resource(report, owner, "calendars.other") == %{status: status}
      assert drain_requests() == []
    end
  end

  test "a flagged calendar can be paused and a changed password can recover it",
       %{path: path, owner: owner} do
    flagged = provision_flagged_calendar(path, owner)
    stage(path, owner, %{"work" => %{"enabled" => false}})
    assert resource(reconcile(path, true), owner, "calendars.work") == %{status: :would_update}
    assert [^flagged] = rows(owner)
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    assert [%{is_active: false, needs_reauth: true} = paused] = rows(owner)
    assert drain_requests() == []

    stage(path, owner, %{"work" => %{"enabled" => true, "password" => @password}})

    for check? <- [true, false] do
      assert_reauth_failure(reconcile(path, check?), owner)
      assert rows(owner) == [paused]
      assert drain_requests() == []
    end

    serve_dav(@other_password)
    recovery = %{"enabled" => true, "password" => @other_password}
    stage(path, owner, %{"work" => recovery})

    assert resource(reconcile(path, true), owner, "calendars.work") == %{
             status: :would_update,
             verification: :deferred
           }

    assert drain_requests() == []
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    assert [%{is_active: true, needs_reauth: false, id: id}] = rows(owner)
    assert %{id: ^id} = BookingIntegrationResolver.resolve(owner.id)
    assert Enum.uniq(drain_requests()) == [{@login, @other_password}]

    assert %Report{ok: true, changed: false} = reconcile(path, false)
    assert drain_requests() == []
  end

  test "apply detects a calendar flagged after preflight before returning unchanged",
       %{path: path, owner: owner} do
    serve_dav()
    stage(path, owner, %{"work" => calendars()})
    assert %Report{ok: true} = reconcile(path, false)
    assert [saved] = rows(owner)
    assert drain_requests() != []

    assert {:ok, %Manifest{} = manifest} = path |> File.read!() |> Manifest.decode()
    assert {:ok, %{accounts: snapshots}} = Preflight.prepare(manifest, path, :apply)
    plan = snapshots[owner.email].calendars["work"]

    assert {:ok, _flagged, true} =
             CalendarIntegrationQueries.flag_needs_reauth(saved, "Login expired")

    binding = {manifest.project_id, owner.email, owner.id}

    assert {:failed, :calendar_reauth_required} =
             CalendarLifecycle.reconcile(binding, "work", plan, :apply)

    assert [%{needs_reauth: true}] = rows(owner)
    assert drain_requests() == []
  end

  defp provision_flagged_calendar(path, owner) do
    serve_dav()
    stage(path, owner, %{"work" => calendars()})
    assert %Report{ok: true} = reconcile(path, false)
    assert [saved] = rows(owner)
    assert %{id: id} = BookingIntegrationResolver.resolve(owner.id)
    assert id == saved.id
    assert drain_requests() != []

    assert {:ok, _flagged, true} =
             CalendarIntegrationQueries.flag_needs_reauth(saved, "Login expired")

    assert [flagged] = rows(owner)
    flagged
  end

  defp assert_reauth_failure(report, owner) do
    refute report.ok
    assert resource(report, owner, "calendars.work") == %{status: :failed}

    assert report.errors == [
             %{account: owner.email, resource: "calendars.work", code: :calendar_reauth_required}
           ]
  end

  defp serve_dav(accepted_password \\ @password) do
    observer = self()

    account = %{
      calendars: [@writable, @busy],
      writable: [@writable],
      read_only: [@busy]
    }

    stub(HTTPClientMock, :request, fn method, url, body, headers, _opts ->
      auth =
        Enum.find_value(headers, fn {name, value} ->
          if String.downcase(to_string(name)) == "authorization", do: value
        end)

      case auth do
        "Basic " <> encoded ->
          [user, password] = encoded |> Base.decode64!() |> String.split(":", parts: 2)
          send(observer, {:dav_request, user, password})

          if password == accepted_password,
            do: CalDAVAccountStub.answer(account, method, url, body),
            else: {:ok, %Req.Response{status: 401}}

        _missing_auth ->
          send(observer, {:dav_request, :missing_auth})
          {:ok, %Req.Response{status: 401}}
      end
    end)
  end

  defp drain_requests do
    receive do
      {:dav_request, username, password} -> [{username, password} | drain_requests()]
      {:dav_request, :missing_auth} -> [:missing_auth | drain_requests()]
    after
      0 -> []
    end
  end

  defp calendars do
    %{
      "provider" => "caldav",
      "base_url" => "https://caldav.example.com",
      "name" => "Work",
      "username" => @login,
      "password" => @password
    }
  end

  defp stage(path, owner, calendars) do
    manifest = %{
      schema_version: 1,
      project_id: "studio",
      accounts: %{owner.email => %{"calendars" => calendars}}
    }

    File.write!(path, Jason.encode!(manifest))
    File.chmod!(path, 0o600)
  end

  defp reconcile(path, check?) do
    assert {:ok, report} = Provisioning.reconcile_calendars_file(path, check: check?)
    report
  end

  defp resource(report, owner, key), do: report.accounts[owner.email].resources[key]
  defp rows(owner), do: CalendarIntegrationQueries.list_all_for_user_encrypted(owner.id)
end
