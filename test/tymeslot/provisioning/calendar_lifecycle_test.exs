defmodule Tymeslot.Provisioning.CalendarLifecycleTest do
  @moduledoc "Exercises managed CalDAV manifests against native discovery and calendar persistence."

  use Tymeslot.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.EmailSending.Destination
  alias Tymeslot.EmailSending.SendingIdentityQueries
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar

  alias Tymeslot.Integrations.Calendar.{
    Blocking,
    CalendarIntegrationQueries,
    Management,
    PrimaryElection,
    Selection
  }

  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.Report
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.{CalDAVAccountStub, FakeSmtpRelay}

  @moduletag :integration
  @moduletag :calendar
  @moduletag :tmp_dir
  @moduletag sync: [:app_env, :logger]

  @base_url "https://caldav.example.com"
  @login "calendar-login-canary@example.com"
  @other "calendar-other-canary@example.com"
  @other_password "calendar-other-secret-canary"
  @other_url "https://new-calendar.example.com"
  @password "calendar-secret-canary"
  @bad_password "calendar-bad-password-canary"
  @writable "/calendars/owner/bookings/"
  @read_only "/calendars/owner/busy/"
  @inaccessible "/calendars/owner/private/"
  @other_writable "/calendars/owner/secondary/"
  @smtp %{
    "host" => "smtp.example.com",
    "security" => "starttls",
    "username" => "mail-user",
    "password" => "mail-pass",
    "from_name" => "Bookings",
    "from_address" => "bookings@example.com"
  }

  defmodule RelayDestination do
    @moduledoc false
    @behaviour Destination

    @impl Destination
    def resolve("smtp.example.com", 587) do
      port = Application.fetch_env!(:tymeslot, :calendar_provisioning_test_relay_port)
      {:ok, %{address: {127, 0, 0, 1}, port: port}}
    end
  end

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{path: Path.join(dir, "project.json"), owner: insert(:user)}
  end

  test "check defers discovery, apply records privileges and identical reapply performs no work",
       %{path: path, owner: owner} do
    serve_dav()
    selection = [@base_url <> @writable, @read_only]
    attrs = Map.put(calendars(), "calendar_paths", selection)
    stage(path, owner, %{"work" => attrs})

    assert %Report{ok: true, changed: true} = check = no_writes(fn -> reconcile(path, true) end)

    assert resource(check, owner, "calendars.work") == %{
             status: :would_create,
             verification: :deferred
           }

    assert rows(owner) == []
    assert drain_requests() == []

    assert %Report{ok: true, changed: true} = apply = reconcile(path, false)
    assert resource(apply, owner, "calendars.work") == %{status: :created}
    assert [%{managed_key: "work", is_active: true} = saved] = rows(owner)
    assert byte_size(saved.password_encrypted) > byte_size(@password)
    assert saved.password_encrypted != @password
    assert saved.password == nil
    assert paths(saved.calendar_paths) == paths([@writable, @read_only])

    assert paths(Selection.blocking_calendars(saved.calendar_list), & &1.path) ==
             paths([@writable, @read_only])

    assert [%{path: @writable}] = Selection.writable_calendars(saved.calendar_list)

    assert %{read_only: true, selected: true} =
             Enum.find(saved.calendar_list, &(&1.path == @read_only))

    refute Enum.any?(saved.calendar_list, &(&1.path == @inaccessible))
    assert saved.default_booking_calendar_id == @writable
    assert PrimaryElection.stored_primary_id(owner.id) == saved.id
    assert %{id: id} = BookingIntegrationResolver.resolve(owner.id)
    assert id == saved.id
    assert drain_requests() != []

    for declaration <- [attrs, %{"calendar_paths" => Enum.reverse(selection)}, %{}] do
      stage(path, owner, %{"work" => declaration})

      for check? <- [true, false] do
        assert %Report{ok: true, changed: false} =
                 repeated = no_writes(fn -> reconcile(path, check?) end)

        assert resource(repeated, owner, "calendars.work") == %{status: :unchanged}
        assert rows(owner) == [saved]
        assert drain_requests() == []
      end
    end
  end

  test "a read-only selected integration contributes busy time without becoming a booking target",
       %{path: path, owner: owner} do
    serve_dav()
    read_only = Map.put(calendars(), "calendar_paths", [@read_only])
    stage(path, owner, %{"work" => read_only})
    assert %Report{ok: true} = reconcile(path, false)
    assert [saved] = rows(owner)
    assert [%{path: @read_only}] = Selection.blocking_calendars(saved.calendar_list)
    assert Selection.writable_calendars(saved.calendar_list) == []
    assert saved.default_booking_calendar_id == nil
    assert PrimaryElection.stored_primary_id(owner.id) == nil
    assert BookingIntegrationResolver.resolve(owner.id) == nil
    refute Calendar.has_bookable_integration?(owner.id)
  end

  test "disabled creation, rename, reactivation and pause preserve unmanaged fields",
       %{path: path, owner: owner} do
    serve_dav()
    stage(path, owner, %{"work" => Map.put(calendars(), "enabled", false)})
    assert %Report{ok: true} = reconcile(path, false)
    assert [%{is_active: false} = saved] = rows(owner)
    assert paths(saved.calendar_paths) == paths([@read_only, @writable, @other_writable])
    assert PrimaryElection.stored_primary_id(owner.id) == nil
    assert drain_requests() != []

    stage(path, owner, %{"work" => %{"name" => "New label", "enabled" => true}})
    assert resource(reconcile(path, true), owner, "calendars.work") == %{status: :would_update}
    assert drain_requests() == []
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    assert [%{name: "New label", is_active: true} = active] = rows(owner)
    assert active.calendar_list == saved.calendar_list
    assert active.password_encrypted == saved.password_encrypted
    assert PrimaryElection.stored_primary_id(owner.id) == active.id
    assert drain_requests() == []

    stage(path, owner, %{"work" => %{"enabled" => false}})
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    assert [%{is_active: false, calendar_list: list}] = rows(owner)
    assert list == active.calendar_list
    assert PrimaryElection.stored_primary_id(owner.id) == nil
    assert drain_requests() == []
  end

  test "missing selections and rejected credential rotation preserve the working row",
       %{path: path, owner: owner} do
    serve_dav()
    stage(path, owner, %{"work" => calendars()})
    assert %Report{ok: true} = reconcile(path, false)
    assert [saved] = rows(owner)

    for change <- [
          %{"calendar_paths" => [@writable, @inaccessible]},
          %{"password" => @bad_password}
        ] do
      stage(path, owner, %{"work" => change})
      {result, log} = with_log([level: :debug, metadata: :all], fn -> reconcile(path, false) end)
      assert %Report{ok: false, changed: false, changes_may_have_occurred: false} = result

      assert result.errors == [
               %{account: owner.email, resource: "calendars.work", code: :calendar_test_failed}
             ]

      assert rows(owner) == [saved]
      redacted(result, log)
    end
  end

  test "a known booking target cannot be removed by a complete selection",
       %{path: path, owner: owner} do
    serve_dav()
    stage(path, owner, %{"work" => calendars()})
    assert %Report{ok: true} = reconcile(path, false)
    assert [saved] = rows(owner)
    assert drain_requests() != []

    stage(path, owner, %{"work" => %{"calendar_paths" => [@read_only]}})

    assert {:error, %Report{ok: false, changed: false} = report} =
             Provisioning.reconcile_calendars_file(path, check: false)

    assert resource(report, owner, "calendars.work") == %{status: :failed}
    assert rows(owner) == [saved]
    assert drain_requests() == []
  end

  test "a verified selection replaces the whole list and preserves the owner's blocking choice",
       %{path: path, owner: owner} do
    serve_dav()
    stage(path, owner, %{"work" => calendars()})
    assert %Report{ok: true} = reconcile(path, false)
    assert [saved] = rows(owner)
    assert drain_requests() != []
    assert {:ok, _row} = Blocking.set_state(saved, @read_only, :show)

    stage(path, owner, %{"work" => %{"calendar_paths" => [@read_only, @writable]}})

    assert resource(reconcile(path, true), owner, "calendars.work") == %{
             status: :would_update,
             verification: :deferred
           }

    assert drain_requests() == []
    assert resource(reconcile(path, false), owner, "calendars.work") == %{status: :updated}
    assert [updated] = rows(owner)
    assert paths(updated.calendar_paths) == paths([@read_only, @writable])
    assert [%{path: @writable}] = Selection.blocking_calendars(updated.calendar_list)
    assert updated.default_booking_calendar_id == saved.default_booking_calendar_id
    assert updated.password_encrypted == saved.password_encrypted
    assert Enum.uniq(drain_requests()) == [{@login, @password}]
  end

  test "a paused unused integration can move to another account, retaining its key and selection",
       %{path: path, owner: owner} do
    serve_dav()

    stage(path, owner, %{
      "work" => Map.put(calendars(), "calendar_paths", [@writable, @read_only])
    })

    assert %Report{ok: true} = reconcile(path, false)
    assert [original] = rows(owner)
    assert drain_requests() != []

    edit = %{"base_url" => @other_url, "username" => @other, "password" => @other_password}
    stage(path, owner, %{"work" => edit})

    assert {:error, %Report{ok: false, changed: false} = refused} =
             Provisioning.reconcile_calendars_file(path, check: false)

    assert %{account: owner.email, resource: "calendars.work", code: :calendar_conflict} in refused.errors
    assert drain_requests() == []
    assert rows(owner) == [original]

    stage(path, owner, %{"work" => %{"enabled" => false}})
    assert %Report{ok: true} = reconcile(path, false)
    assert drain_requests() == []

    serve_dav(fn _depth -> :ok end, @other_password)
    stage(path, owner, %{"work" => Map.put(edit, "enabled", true)})

    assert resource(reconcile(path, true), owner, "calendars.work") == %{
             status: :would_update,
             verification: :deferred
           }

    assert %Report{ok: true, changed: true} = reconcile(path, false)
    assert [updated] = rows(owner)
    assert updated.id == original.id
    assert updated.is_active
    assert updated.base_url == edit["base_url"]
    assert updated.calendar_paths == original.calendar_paths
    assert updated.password_encrypted != original.password_encrypted
    assert Enum.uniq(drain_requests()) == [{@other, @other_password}]
  end

  test "an origin change with either credential omitted is refused in check and apply",
       %{path: path, owner: owner} do
    serve_dav()
    stage(path, owner, %{"work" => Map.put(calendars(), "enabled", false)})
    assert %Report{ok: true} = reconcile(path, false)
    assert [original] = rows(owner)
    assert drain_requests() != []

    observer = self()

    stub(HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      send(observer, :unexpected_provider_contact)
      {:ok, %Req.Response{status: 401}}
    end)

    for url <- [@other_url, @base_url <> ":8443", @base_url <> ":80"],
        credentials <- [%{}, %{"username" => @login}, %{"password" => @password}],
        check? <- [true, false] do
      stage(path, owner, %{"work" => Map.put(credentials, "base_url", url)})

      {result, log} =
        with_log([level: :debug, metadata: :all], fn ->
          no_writes(fn -> Provisioning.reconcile_calendars_file(path, check: check?) end)
        end)

      assert {:error, %Report{ok: false, changed: false} = refused} = result

      assert resource(refused, owner, "calendars.work") == %{status: :failed}
      assert resource(refused, owner, "account") == %{status: :blocked}

      assert %{account: owner.email, resource: "calendars.work", code: :invalid_manifest} in refused.errors

      assert rows(owner) == [original]
      refute_received :unexpected_provider_contact
      redacted(refused, log)
    end
  end

  test "a same-origin path change keeps omitted credentials for verification",
       %{path: path, owner: owner} do
    serve_dav()
    stage(path, owner, %{"work" => Map.put(calendars(), "enabled", false)})
    assert %Report{ok: true} = reconcile(path, false)
    assert [original] = rows(owner)
    assert drain_requests() != []

    stage(path, owner, %{"work" => %{"base_url" => "https://CALDAV.EXAMPLE.COM:443/team"}})

    assert resource(reconcile(path, true), owner, "calendars.work") == %{
             status: :would_update,
             verification: :deferred
           }

    assert drain_requests() == []
    assert %Report{ok: true, changed: true} = reconcile(path, false)
    assert [updated] = rows(owner)
    assert updated.base_url == @base_url <> "/team"
    assert updated.username_encrypted == original.username_encrypted
    assert updated.password_encrypted == original.password_encrypted
    assert Enum.uniq(drain_requests()) == [{@login, @password}]
  end

  test "a dashboard edit racing discovery wins without replacing its selection or credentials",
       %{path: path, owner: owner} do
    serve_dav()
    stage(path, owner, %{"work" => calendars()})
    assert %Report{ok: true} = reconcile(path, false)
    assert [saved] = rows(owner)
    assert drain_requests() != []
    parent = self()
    token = make_ref()

    serve_dav(fn depth ->
      if depth == "1" do
        send(parent, {:dav_discovering, self(), token})

        receive do
          {^token, :continue} -> :ok
        after
          5_000 -> flunk("discovery was not resumed")
        end
      end
    end)

    stage(path, owner, %{"work" => %{"calendar_paths" => [@writable, @read_only]}})
    task = Task.async(fn -> Provisioning.reconcile_calendars_file(path, check: false) end)
    assert_receive {:dav_discovering, discoverer, ^token}, 5_000
    assert {:ok, _row} = Management.update_calendar_integration(saved, %{name: "Dashboard label"})
    assert [dashboard] = rows(owner)
    send(discoverer, {token, :continue})

    assert {:ok, %Report{ok: false, changed: false} = result} = Task.await(task)

    assert result.errors == [
             %{account: owner.email, resource: "calendars.work", code: :concurrent_change}
           ]

    assert rows(owner) == [dashboard]
  end

  test "only the failed calendar needs a probe on retry and SMTP stays converged",
       %{path: path, owner: owner} do
    certificates = FakeSmtpRelay.certificates(~c"smtp.example.com")
    relay = FakeSmtpRelay.start(starttls: certificates, auth_users: %{"mail-user" => "mail-pass"})

    with_config(:tymeslot,
      custom_sender_enabled: true,
      custom_sender_cacertfile: certificates.cacertfile,
      custom_sender_destination_module: RelayDestination,
      calendar_provisioning_test_relay_port: relay.port
    )

    smtp = Map.put(@smtp, "enabled", true)
    serve_dav()
    first = calendars()
    second = %{first | "username" => @other, "password" => @bad_password}
    stage(path, owner, %{"a" => first, "b" => second}, smtp)

    assert %Report{ok: false, changed: true} = partial = reconcile(path, false)
    assert resource(partial, owner, "smtp") == %{status: :created}
    assert resource(partial, owner, "calendars.a") == %{status: :created}
    assert resource(partial, owner, "calendars.b") == %{status: :failed}
    assert [%{managed_key: "a"}] = rows(owner)
    assert_received {:smtp_relay, {:message, _body}}
    assert %{enabled: true} = sender = SendingIdentityQueries.get_for_user(owner.id)

    assert Enum.sort(Enum.uniq(drain_requests())) ==
             Enum.sort([{@login, @password}, {@other, @bad_password}])

    stage(path, owner, %{"a" => first, "b" => %{second | "password" => @password}}, smtp)
    assert %Report{ok: true, changed: true} = retried = reconcile(path, false)
    assert resource(retried, owner, "calendars.a") == %{status: :unchanged}
    assert resource(retried, owner, "calendars.b") == %{status: :created}
    assert resource(retried, owner, "smtp") == %{status: :unchanged}
    assert Enum.uniq(drain_requests()) == [{@other, @password}]
    refute_received {:smtp_relay, {:message, _body}}
    assert SendingIdentityQueries.get_for_user(owner.id) == sender
  end

  test "an exhausted per-owner budget prevents network work for that owner only",
       %{path: path, owner: owner} do
    for _attempt <- 1..20 do
      assert :ok = RateLimiter.check_connection_test_rate_limit(:caldav, {:user, owner.id})
    end

    serve_dav()
    stage(path, owner, %{"work" => calendars()})
    assert %Report{ok: false} = denied = reconcile(path, false)
    assert [%{resource: "calendars.work", code: :dependency_failed}] = denied.errors
    assert rows(owner) == []
    assert drain_requests() == []

    other = insert(:user)
    stage(path, other, %{"work" => calendars()})
    assert %Report{ok: true} = reconcile(path, false)
    assert [%{managed_key: "work"}] = rows(other)
    assert drain_requests() != []
  end

  defp serve_dav(hook \\ fn _depth -> :ok end, accepted_password \\ @password) do
    observer = self()

    account = %{
      calendars: [@read_only, @writable, @inaccessible, @other_writable],
      writable: [@writable, @other_writable],
      read_only: [@read_only],
      inaccessible: [@inaccessible]
    }

    stub(HTTPClientMock, :request, fn :propfind, url, body, headers, _opts ->
      auth = header(headers, "authorization")
      depth = header(headers, "depth")

      with "Basic " <> encoded <- auth,
           {:ok, user_pass} <- Base.decode64(encoded),
           [username, password] <- String.split(user_pass, ":", parts: 2) do
        send(observer, {:dav_request, username, password})
        hook.(depth)

        if password == accepted_password do
          CalDAVAccountStub.answer(account, :propfind, url, body)
        else
          {:ok, %Req.Response{status: 401, body: @bad_password}}
        end
      else
        _not_basic -> {:ok, %Req.Response{status: 401}}
      end
    end)
  end

  defp header(headers, key) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(to_string(name)) == key, do: value
    end)
  end

  defp drain_requests do
    receive do
      {:dav_request, username, password} -> [{username, password} | drain_requests()]
    after
      0 -> []
    end
  end

  defp calendars do
    %{
      "provider" => "caldav",
      "base_url" => @base_url,
      "name" => "Work",
      "username" => @login,
      "password" => @password
    }
  end

  defp stage(path, owner, calendars, smtp \\ nil) do
    declaration = %{"calendars" => calendars}
    declaration = if smtp, do: Map.put(declaration, "smtp", smtp), else: declaration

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
    assert {:ok, report} = Provisioning.reconcile_calendars_file(path, check: check?)
    report
  end

  defp resource(report, owner, key), do: report.accounts[owner.email].resources[key]
  defp rows(owner), do: CalendarIntegrationQueries.list_all_for_user_encrypted(owner.id)
  defp paths(paths, getter \\ &Function.identity/1), do: Enum.sort(Enum.map(paths, getter))

  defp redacted(report, log) do
    output = Report.encode(report) <> log

    for secret <- [
          @login,
          @other,
          @password,
          @other_password,
          @bad_password,
          "#{@login}:#{@bad_password}"
        ] do
      refute output =~ secret
      refute output =~ Base.encode64(secret)
    end
  end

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
