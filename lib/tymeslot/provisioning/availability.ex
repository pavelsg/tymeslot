defmodule Tymeslot.Provisioning.Availability do
  @moduledoc """
  Reconciles declared weekdays and policy fields on an owner's default
  availability schedule. Writes use the native day and break representation,
  with each gap between intervals stored as a break.
  """

  require Logger

  alias Tymeslot.Availability

  alias Tymeslot.Availability.{
    AvailabilityScheduleQueries,
    AvailabilityScheduleSchema,
    Breaks,
    Schedules,
    WeeklyAvailabilityQueries,
    WeeklySchedule,
    Window
  }

  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Provisioning.{Identity, PreflightQueries, Report}
  alias Tymeslot.Repo
  alias Tymeslot.Utils.DateTimeUtils
  alias Tymeslot.Validation.Constraints

  @weekdays ~w(monday tuesday wednesday thursday friday saturday sunday)
            |> Enum.with_index(1)
            |> Map.new()
  @policy_fields Constraints.scheduling_policy_fields()
  @day_fields [:is_available, :start_time, :end_time, :ends_next_day]
  @closed %{is_available: false, start_time: nil, end_time: nil, ends_next_day: false}

  @typep day :: %{hours: map(), gaps: [{Time.t(), Time.t()}]}
  @typep values :: %{weekly: %{integer() => day()}, policy: map()}
  @type plan :: %{
          schedule_id: pos_integer() | nil,
          timezone: String.t() | nil,
          before: values(),
          desired: values()
        }
  @typep owner :: {String.t(), String.t(), pos_integer() | nil}

  @doc "The strict wire fields accepted by the provisioning manifest decoder."
  @spec manifest_fields() :: map()
  def manifest_fields do
    fields = Map.new(@policy_fields, &{Atom.to_string(&1), :integer})
    Map.put(fields, "weekly", Map.new(@weekdays, fn {name, _day} -> {name, :strings} end))
  end

  @doc "Validates availability and captures only the declared settings from local state."
  @spec prepare(ProfileSchema.t() | nil, map(), map()) ::
          {:ok, plan()} | {:error, :invalid_manifest | :dependency_failed}
  def prepare(profile, attrs, profile_attrs) do
    with {:ok, desired} <- parse(attrs),
         {:ok, schedule} <- default_schedule(profile, desired) do
      rows = if schedule, do: read_days(schedule, desired.weekly), else: %{}
      before = if schedule, do: current_values(schedule, rows, desired), else: defaults(desired)
      timezone = if map_size(desired.weekly) > 0, do: profile_attrs["timezone"]

      {:ok,
       %{
         schedule_id: schedule && schedule.id,
         timezone: timezone,
         before: before,
         desired: desired
       }}
    end
  end

  @doc "Predicts or applies the availability changes and refreshes booking state after commit."
  @spec reconcile(owner(), plan(), Report.mode()) :: Report.outcome()
  def reconcile(_owner, plan, :check) do
    cond do
      plan.before == plan.desired -> :unchanged
      is_nil(plan.schedule_id) -> :would_create
      true -> :would_update
    end
  end

  def reconcile({_project, _email, nil}, _plan, :apply), do: :blocked

  def reconcile(
        {_project, _email, _user_id},
        %{desired: %{weekly: weekly, policy: policy}},
        :apply
      )
      when map_size(weekly) == 0 and map_size(policy) == 0,
      do: :unchanged

  def reconcile({_project, _email, user_id} = owner, plan, :apply) do
    case transact(owner, plan) do
      {:ok, :unchanged} ->
        :unchanged

      {:ok, status} ->
        Availability.changed(user_id)
        status

      {:error, code} ->
        {:failed, code}
    end
  end

  defp transact(owner, plan) do
    Repo.transaction(fn -> reconcile_locked(owner, plan) end)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Could not confirm provisioned availability commit",
        error_type: error.__struct__
      )

      {:error, :outcome_unknown}
  end

  defp reconcile_locked({project, email, user_id}, plan) do
    with :ok <-
           Identity.verify_bound_owner(project, email, user_id, PreflightQueries.lock_user(email)),
         %ProfileSchema{} = profile <- PreflightQueries.lock_profile(user_id),
         true <- is_nil(plan.timezone) or Profiles.timezone(profile) == plan.timezone,
         %AvailabilityScheduleSchema{} = schedule <-
           AvailabilityScheduleQueries.lock_default(profile.id),
         true <- is_nil(plan.schedule_id) or plan.schedule_id == schedule.id do
      apply_plan(schedule, plan)
    else
      {:error, code} -> Repo.rollback(code)
      _changed -> Repo.rollback(:concurrent_change)
    end
  rescue
    error in [DBConnection.ConnectionError, Ecto.ConstraintError, Postgrex.Error] ->
      Logger.warning("Provisioned availability write rolled back", error_type: error.__struct__)
      Repo.rollback(:dependency_failed)
  end

  defp apply_plan(schedule, plan) do
    rows =
      plan.desired.weekly
      |> Map.keys()
      |> Enum.sort()
      |> Map.new(&{&1, WeeklySchedule.lock_day_availability(schedule.id, &1)})

    current = current_values(schedule, rows, plan.desired)

    cond do
      current == plan.desired ->
        :unchanged

      drifted?(current.weekly, plan.before.weekly, plan.desired.weekly) or
          drifted?(current.policy, plan.before.policy, plan.desired.policy) ->
        Repo.rollback(:concurrent_change)

      true ->
        with :ok <- write_week(schedule, rows, current.weekly, plan.desired.weekly),
             :ok <- write_policy(schedule, current.policy, plan.desired.policy) do
          if is_nil(plan.schedule_id), do: :created, else: :updated
        else
          {:error, _reason} -> Repo.rollback(:dependency_failed)
        end
    end
  end

  defp drifted?(current, before, desired) do
    Enum.any?(current, fn {key, value} -> value != before[key] and value != desired[key] end)
  end

  defp write_week(schedule, rows, current, desired) do
    desired
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn {day, target}, :ok ->
      if current[day] == target do
        {:cont, :ok}
      else
        case write_day(schedule.id, day, rows[day], current[day], target) do
          :ok -> {:cont, :ok}
          {:error, _reason} = error -> {:halt, error}
        end
      end
    end)
  end

  defp write_day(schedule_id, day, row, current, target) do
    result =
      case row do
        nil -> WeeklySchedule.create_day_availability(schedule_id, day, target.hours)
        existing -> WeeklyAvailabilityQueries.update_weekly_availability(existing, target.hours)
      end

    with {:ok, saved} <- result do
      if current.gaps == target.gaps,
        do: :ok,
        else: Breaks.replace_breaks(saved, gap_attrs(target.gaps))
    end
  end

  defp gap_attrs(gaps) do
    Enum.with_index(gaps, fn {start_time, end_time}, sort_order ->
      %{start_time: start_time, end_time: end_time, label: nil, sort_order: sort_order}
    end)
  end

  defp write_policy(_schedule, policy, policy), do: :ok

  defp write_policy(schedule, _current, desired) do
    with {:ok, _saved} <- AvailabilityScheduleQueries.update_policy(schedule, desired), do: :ok
  end

  defp default_schedule(nil, _desired), do: {:ok, nil}

  defp default_schedule(_profile, %{weekly: weekly, policy: policy})
       when map_size(weekly) == 0 and map_size(policy) == 0,
       do: {:ok, nil}

  defp default_schedule(profile, _desired) do
    case Schedules.get_default(profile.id) do
      nil -> {:error, :dependency_failed}
      schedule -> {:ok, schedule}
    end
  end

  defp read_days(schedule, weekly) do
    Map.new(weekly, fn {day, _desired} ->
      {day, WeeklySchedule.get_day_availability(schedule.id, day)}
    end)
  end

  defp current_values(schedule, rows, desired) do
    weekly = Map.new(rows, fn {day, row} -> {day, day_values(row)} end)
    %{weekly: weekly, policy: Map.take(schedule, Map.keys(desired.policy))}
  end

  defp day_values(nil), do: %{hours: @closed, gaps: []}

  defp day_values(row) do
    gaps = row.breaks |> Enum.map(&{&1.start_time, &1.end_time}) |> Enum.sort_by(&gap_order/1)
    %{hours: Map.take(row, @day_fields), gaps: gaps}
  end

  defp defaults(desired) do
    weekly =
      Map.new(desired.weekly, fn {day, _desired} ->
        {day, %{hours: WeeklyAvailabilityQueries.default_day_attrs(day), gaps: []}}
      end)

    %{
      weekly: weekly,
      policy: Map.take(Constraints.scheduling_policy_defaults(), Map.keys(desired.policy))
    }
  end

  defp parse(attrs) do
    policy =
      for key <- @policy_fields,
          {:ok, value} <- [Map.fetch(attrs, Atom.to_string(key))],
          into: %{},
          do: {key, value}

    with true <- Enum.all?(policy, fn {_field, value} -> is_integer(value) end),
         %{valid?: true} <-
           AvailabilityScheduleSchema.policy_changeset(%AvailabilityScheduleSchema{}, policy),
         {:ok, weekly} <- parse_week(Map.get(attrs, "weekly", %{})) do
      {:ok, %{weekly: weekly, policy: policy}}
    else
      _invalid -> {:error, :invalid_manifest}
    end
  end

  defp parse_week(weekly) when is_map(weekly) do
    Enum.reduce_while(weekly, {:ok, %{}}, fn {day, intervals}, {:ok, acc} ->
      with {:ok, weekday} <- Map.fetch(@weekdays, day),
           {:ok, value} <- parse_day(intervals) do
        {:cont, {:ok, Map.put(acc, weekday, value)}}
      else
        :error -> {:halt, :error}
      end
    end)
  end

  defp parse_week(_weekly), do: :error

  defp parse_day([]), do: {:ok, %{hours: @closed, gaps: []}}

  defp parse_day(intervals) when is_list(intervals) do
    with {:ok, parsed} <- parse_intervals(intervals) do
      parsed
      |> Enum.sort_by(&gap_order/1)
      |> day_window()
    end
  end

  defp parse_day(_intervals), do: :error

  defp parse_intervals(intervals) do
    Enum.reduce_while(intervals, {:ok, []}, fn interval, {:ok, acc} ->
      case parse_interval(interval) do
        {:ok, range} -> {:cont, {:ok, [range | acc]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp parse_interval(
         <<start_hour::binary-size(2), ":", start_minute::binary-size(2), "-",
           end_hour::binary-size(2), ":", end_minute::binary-size(2)>>
       ) do
    with {:ok, start_time} <- DateTimeUtils.parse_hhmm(start_hour <> ":" <> start_minute),
         {:ok, end_time} <- DateTimeUtils.parse_hhmm(end_hour <> ":" <> end_minute),
         true <- Window.valid?(start_time, end_time, false) do
      {:ok, {start_time, end_time}}
    else
      _invalid -> :error
    end
  end

  defp parse_interval(_text), do: :error

  defp day_window([{start_time, initial_end} | rest]) do
    result =
      Enum.reduce_while(rest, {initial_end, []}, fn {next_start, next_end},
                                                    {previous_end, gaps} ->
        case Time.compare(next_start, previous_end) do
          :lt -> {:halt, :error}
          :eq -> {:cont, {next_end, gaps}}
          :gt -> {:cont, {next_end, [{previous_end, next_start} | gaps]}}
        end
      end)

    case result do
      :error ->
        :error

      {end_time, gaps} ->
        hours = %{
          is_available: true,
          start_time: start_time,
          end_time: end_time,
          ends_next_day: false
        }

        {:ok, %{hours: hours, gaps: Enum.reverse(gaps)}}
    end
  end

  defp gap_order({start_time, end_time}),
    do: {Time.to_seconds_after_midnight(start_time), Time.to_seconds_after_midnight(end_time)}
end
