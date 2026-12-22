defmodule Tymeslot.Provisioning.AvailabilityTest do
  @moduledoc "Checks how the project RPC reconciles native default availability schedules."

  use Tymeslot.DataCase, async: true

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Availability

  alias Tymeslot.Availability.{
    AvailabilityActions,
    AvailabilityOverrideQueries,
    Breaks,
    Schedules,
    SlotGrid,
    WeeklySchedule
  }

  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.Availability, as: ProvisionedAvailability
  alias Tymeslot.Provisioning.{ClaimQueries, Report}
  alias Tymeslot.Security.Password

  @moduletag :availability
  @moduletag :integration
  @moduletag :tmp_dir

  @project "studio"
  @owner "owner@example.com"

  setup %{tmp_dir: directory} do
    File.chmod!(directory, 0o700)
    %{path: Path.join(directory, "manifest.json")}
  end

  test "check defers writes and apply configures a new profile's local split hours", %{path: path} do
    hash = Password.hash_password("Fixture password for an availability host")

    declaration = %{
      "account" => %{"password_hash" => hash, "locale" => "en"},
      "profile" => %{"timezone" => "Europe/Madrid"},
      "availability" => %{
        "weekly" => %{
          "monday" => ["09:00-13:00", "14:00-17:00"],
          "tuesday" => []
        },
        "buffer_before_minutes" => 10,
        "buffer_after_minutes" => 25,
        "min_advance_hours" => 4,
        "advance_booking_days" => 30
      }
    }

    stage(path, %{@owner => declaration})

    assert {:ok, %Report{ok: true, changed: true} = preview} =
             without_writes(fn -> reconcile(path, true) end)

    assert resource(preview, @owner) == %{status: :would_create}
    assert {:error, :not_found} = UserQueries.get_user_by_email(@owner)

    assert {:ok, %Report{ok: true, changed: true} = applied} = reconcile(path, false)
    assert resource(applied, @owner) == %{status: :created}

    assert {:ok, user} = UserQueries.get_user_by_email(@owner)
    assert %{timezone: "Europe/Madrid"} = profile = Profiles.get_profile(user.id)

    assert [%{name: "Intro call", duration_minutes: 30}] =
             MeetingTypes.get_all_meeting_types(user.id)

    assert %{
             buffer_before_minutes: 10,
             buffer_after_minutes: 25,
             min_advance_hours: 4,
             advance_booking_days: 30
           } = schedule = Schedules.get_default(profile.id)

    assert %{is_available: true, start_time: ~T[09:00:00], end_time: ~T[17:00:00]} =
             WeeklySchedule.get_day_availability(schedule.id, 3)

    assert %{is_available: false, breaks: []} =
             WeeklySchedule.get_day_availability(schedule.id, 2)

    # The offering grid reads the saved local hours and excludes the gap.
    # In June, Madrid is two hours ahead of UTC.
    assert {:ok, starts} =
             SlotGrid.starts_for_date(~D[2030-06-03], 30, profile.timezone, "Etc/UTC", %{
               schedule_id: schedule.id,
               slot_interval_minutes: 30
             })

    expected_hours =
      Enum.flat_map([7, 8, 9, 10, 12, 13, 14], fn hour -> [{hour, 0}, {hour, 30}] end)

    assert Enum.map(starts, &{&1.hour, &1.minute}) == expected_hours
  end

  test "changes only declared weekdays and policy on the current default schedule", %{path: path} do
    user = insert(:user, email: @owner)
    profile = insert(:profile, user: user)
    assert {:ok, default} = Schedules.create_default(profile.id)
    assert {:ok, _meeting} = MeetingTypes.create_default_meeting_type(user.id)
    assert {:ok, alternate} = Schedules.create(profile.id, %{name: "Alternate hours"})
    assert {:ok, _claim} = ClaimQueries.insert(@project, @owner, user.id)

    assert {:ok, default} =
             Schedules.update_policy(default, %{
               buffer_after_minutes: 45,
               advance_booking_days: 60
             })

    assert {:ok, override} =
             AvailabilityOverrideQueries.create_override(%{
               schedule_id: default.id,
               date: ~D[2030-06-03],
               override_type: :custom_hours,
               start_time: ~T[08:00:00],
               end_time: ~T[16:00:00],
               reason: "Summer hours"
             })

    monday = WeeklySchedule.get_day_availability(default.id, 1)
    wednesday = WeeklySchedule.get_day_availability(default.id, 3)
    thursday = WeeklySchedule.get_day_availability(default.id, 4)
    assert {:ok, _break} = Breaks.add_break(monday.id, ~T[10:30:00], ~T[11:00:00], "Old break")
    assert {:ok, _break} = Breaks.add_break(wednesday.id, ~T[12:00:00], ~T[13:00:00], "Lunch")
    assert {:ok, _break} = Breaks.add_break(thursday.id, ~T[12:00:00], ~T[13:00:00], "Lunch")
    preserved_day = WeeklySchedule.get_day_availability(default.id, 3)
    alternate_days = WeeklySchedule.get_weekly_schedule(alternate.id)
    meeting_types = MeetingTypes.get_all_meeting_types(user.id)

    fields = %{
      "weekly" => %{"monday" => ["10:00-12:00", "13:00-16:00"], "thursday" => []},
      "min_advance_hours" => 5
    }

    stage(path, %{@owner => %{"availability" => fields}})
    :ok = Availability.subscribe(user.id)
    user_id = user.id

    assert {:ok, %Report{ok: true, changed: true} = preview} =
             without_writes(fn -> reconcile(path, true) end)

    assert resource(preview, @owner) == %{status: :would_update}
    refute_received {:availability_changed, ^user_id}

    assert {:ok, %Report{ok: true, changed: true} = applied} = reconcile(path, false)
    assert resource(applied, @owner) == %{status: :updated}
    assert_received {:availability_changed, ^user_id}
    refute_received {:availability_changed, ^user_id}

    assert %{is_available: true, start_time: ~T[10:00:00], end_time: ~T[16:00:00], breaks: [gap]} =
             WeeklySchedule.get_day_availability(default.id, 1)

    assert %{start_time: ~T[12:00:00], end_time: ~T[13:00:00]} = gap
    assert %{is_available: false, breaks: []} = WeeklySchedule.get_day_availability(default.id, 4)
    assert WeeklySchedule.get_day_availability(default.id, 3) == preserved_day
    assert WeeklySchedule.get_weekly_schedule(alternate.id) == alternate_days
    assert Schedules.get_for_profile(alternate.id, profile.id) == alternate
    assert MeetingTypes.get_all_meeting_types(user.id) == meeting_types

    assert [^override] =
             AvailabilityOverrideQueries.get_overrides_by_schedule_and_date_range(
               default.id,
               override.date,
               override.date
             )

    schedule = Schedules.get_default(profile.id)
    assert schedule.id == default.id
    assert schedule.name == default.name

    assert {schedule.buffer_after_minutes, schedule.min_advance_hours,
            schedule.advance_booking_days} ==
             {45, 5, 60}

    for check? <- [true, false] do
      assert {:ok, %Report{ok: true, changed: false} = retry} =
               without_writes(fn -> reconcile(path, check?) end)

      assert resource(retry, @owner) == %{status: :unchanged}
      refute_received {:availability_changed, ^user_id}
    end
  end

  test "invalid intervals and numeric policies block all account work in both modes", %{
    path: path
  } do
    valid = insert(:user, email: "alpha@example.com")
    invalid = insert(:user, email: @owner)

    for availability <- invalid_settings(), check? <- [true, false] do
      stage(path, %{
        valid.email => %{"availability" => %{"weekly" => %{"monday" => []}}},
        @owner => %{"availability" => availability}
      })

      assert {:error, %Report{ok: false, changed: false} = report} =
               without_writes(fn -> reconcile(path, check?) end)

      assert %{account: @owner, resource: "availability", code: :invalid_manifest} in report.errors
      assert resource(report, valid.email) == %{status: :blocked}
      assert ClaimQueries.lookup([valid.email, @owner], [valid.id, invalid.id]) == []
      refute Profiles.get_profile(valid.id)
      refute Profiles.get_profile(invalid.id)
    end
  end

  test "rejects malformed or unknown availability declarations", %{path: path} do
    for availability <- [
          %{"weekly" => %{"Monday" => []}},
          %{"weekly" => %{"monday" => "09:00-13:00"}},
          %{"buffer_before_minutes" => "15"},
          %{"advance_booking_days" => nil},
          %{"schedule_id" => 1}
        ],
        check? <- [true, false] do
      stage(path, %{@owner => %{"availability" => availability}})

      assert {:error, %Report{ok: false, changed: false, accounts: %{}, errors: [error]}} =
               without_writes(fn -> reconcile(path, check?) end, false)

      assert error == %{account: nil, resource: "manifest", code: :invalid_manifest}
    end
  end

  test "an empty availability block has nothing to manage" do
    user = insert(:user, email: @owner)
    profile = insert(:profile, user: user)
    assert {:ok, _claim} = ClaimQueries.insert(@project, @owner, user.id)
    assert {:ok, plan} = ProvisionedAvailability.prepare(profile, %{}, %{})

    owner = {@project, @owner, user.id}
    assert :unchanged = ProvisionedAvailability.reconcile(owner, plan, :check)

    assert :unchanged =
             without_writes(
               fn -> ProvisionedAvailability.reconcile(owner, plan, :apply) end,
               false
             )

    refute Schedules.get_default(profile.id)
  end

  test "an existing profile missing its default schedule is refused before apply", %{path: path} do
    user = insert(:user, email: @owner)
    profile = insert(:profile, user: user)
    stage(path, %{@owner => %{"availability" => %{"weekly" => %{"monday" => []}}}})

    for check? <- [true, false] do
      assert {:error, %Report{ok: false, changed: false} = report} =
               without_writes(fn -> reconcile(path, check?) end)

      assert %{account: @owner, resource: "availability", code: :dependency_failed} in report.errors
      assert ClaimQueries.lookup([@owner], [user.id]) == []
      refute Schedules.get_default(profile.id)
    end
  end

  test "a stale availability plan preserves conflicting dashboard edits and converges when they match" do
    user = insert(:user, email: @owner)
    profile = insert(:profile, user: user)
    assert {:ok, default} = Schedules.create_default(profile.id)
    assert {:ok, _claim} = ClaimQueries.insert(@project, @owner, user.id)

    fields = %{"weekly" => %{"monday" => ["10:00-17:00"]}, "min_advance_hours" => 5}
    assert {:ok, plan} = ProvisionedAvailability.prepare(profile, fields, %{})

    assert {:ok, _day} =
             AvailabilityActions.update_day_hours(profile.id, default.id, 1, "11:00", "17:00")

    owner = {@project, @owner, user.id}

    assert {:failed, :concurrent_change} =
             without_writes(fn -> ProvisionedAvailability.reconcile(owner, plan, :apply) end)

    assert %{start_time: ~T[11:00:00]} = WeeklySchedule.get_day_availability(default.id, 1)
    assert Schedules.get_default(profile.id).min_advance_hours == 3

    assert {:ok, _day} =
             AvailabilityActions.update_day_hours(profile.id, default.id, 1, "10:00", "17:00")

    assert {:ok, _day} =
             AvailabilityActions.update_day_hours(profile.id, default.id, 2, "12:00", "17:00")

    assert :updated = ProvisionedAvailability.reconcile(owner, plan, :apply)
    assert %{start_time: ~T[12:00:00]} = WeeklySchedule.get_day_availability(default.id, 2)
    assert Schedules.get_default(profile.id).min_advance_hours == 5

    assert :unchanged =
             without_writes(fn -> ProvisionedAvailability.reconcile(owner, plan, :apply) end)
  end

  test "a concurrent default-schedule switch leaves both schedules as the dashboard set them" do
    user = insert(:user, email: @owner)
    profile = insert(:profile, user: user)
    assert {:ok, previous_default} = Schedules.create_default(profile.id)
    assert {:ok, alternate} = Schedules.create(profile.id, %{name: "Alternate hours"})
    assert {:ok, _claim} = ClaimQueries.insert(@project, @owner, user.id)

    fields = %{"weekly" => %{"monday" => ["10:00-17:00"]}}
    assert {:ok, plan} = ProvisionedAvailability.prepare(profile, fields, %{})

    assert {:ok, _default} = Schedules.set_default(alternate)

    assert {:failed, :concurrent_change} =
             without_writes(fn ->
               ProvisionedAvailability.reconcile({@project, @owner, user.id}, plan, :apply)
             end)

    assert Schedules.get_default(profile.id).id == alternate.id

    assert %{start_time: ~T[09:00:00]} =
             WeeklySchedule.get_day_availability(alternate.id, 1)

    assert %{start_time: ~T[09:00:00]} =
             WeeklySchedule.get_day_availability(previous_default.id, 1)
  end

  defp invalid_settings do
    invalid_days = [
      ["9:00-13:00"],
      ["09:00-13:00:00"],
      ["09:00-24:00"],
      ["09:30-09:00"],
      ["09:00-09:00"],
      ["09:00-13:00", "bad interval"],
      ["09:00-13:00", "12:00-14:00"],
      ["09:00-13:00", "09:00-13:00"]
    ]

    Enum.map(invalid_days, &%{"weekly" => %{"monday" => &1}}) ++
      [
        %{"buffer_before_minutes" => -1},
        %{"buffer_after_minutes" => 121},
        %{"min_advance_hours" => 169},
        %{"advance_booking_days" => 0}
      ]
  end

  defp reconcile(path, check?), do: Provisioning.reconcile_calendars_file(path, check: check?)
  defp resource(report, email), do: report.accounts[email].resources["availability"]

  defp stage(path, accounts) do
    File.write!(
      path,
      Jason.encode!(%{schema_version: 1, project_id: @project, accounts: accounts})
    )

    File.chmod!(path, 0o600)
  end

  defp without_writes(fun, reads? \\ true) do
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:tymeslot, :repo, :query],
        &__MODULE__.observe_query/4,
        {self(), ref}
      )

    result =
      try do
        fun.()
      after
        :telemetry.detach(ref)
      end

    if reads?, do: assert_received({^ref, :read}), else: refute_received({^ref, :read})
    refute_received {^ref, :write}
    result
  end

  @doc false
  @spec observe_query(term(), map(), map(), {pid(), reference()}) :: :ok
  def observe_query(_event, _measurements, %{query: query}, {pid, ref}) do
    if self() == pid do
      case String.split(query, " ", parts: 2) do
        ["SELECT", _rest] -> send(pid, {ref, :read})
        [verb, _rest] when verb in ["INSERT", "UPDATE", "DELETE"] -> send(pid, {ref, :write})
        _other -> :ok
      end
    end

    :ok
  end
end
