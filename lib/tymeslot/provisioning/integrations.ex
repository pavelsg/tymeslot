defmodule Tymeslot.Provisioning.Integrations do
  @moduledoc """
  Local validation of SMTP candidates and unattended calendar declarations.
  Connection tests, discovery and test budgets belong to the apply path.
  """

  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.ProvisioningCandidate

  alias Tymeslot.Integrations.Calendar.{CalendarIntegrationQueries, ManagedAccount}
  alias Tymeslot.Provisioning.CalendarPlan

  @doc """
  Prepares the SMTP plan using the supplied fields, retained credentials
  and deployment setting. This does not test the relay.
  Apply must also check owner access, since a configured feature checker can
  have side effects and a new owner has no ID during preflight.
  """
  @spec smtp(UserSchema.t() | nil, map()) ::
          {:ok, ProvisioningCandidate.t()} | {:error, atom()}
  def smtp(user, %{"enabled" => false} = attrs) when map_size(attrs) == 1 do
    ProvisioningCandidate.prepare(user && user.id, attrs)
  end

  def smtp(user, attrs) do
    cond do
      not EmailSending.deployment_enabled?() -> {:error, :smtp_feature_disabled}
      user && is_nil(user.verified_at) -> {:error, :smtp_test_failed}
      true -> ProvisioningCandidate.prepare(user && user.id, attrs)
    end
  end

  @doc """
  Plans the owner's managed calendar changes and checks both active and paused
  rows for conflicts. An unmanaged integration can occupy a provider account
  but cannot satisfy a managed key.
  """
  @spec calendars(UserSchema.t() | nil, map()) ::
          %{String.t() => {:ok, CalendarPlan.t()} | {:error, atom()}}
  def calendars(_user, calendars) when map_size(calendars) == 0, do: %{}

  def calendars(user, calendars) do
    rows = if user, do: CalendarIntegrationQueries.list_all_for_user_encrypted(user.id), else: []
    managed = for row <- rows, is_binary(row.managed_key), into: %{}, do: {row.managed_key, row}

    candidates =
      Map.new(calendars, fn {key, attrs} -> {key, CalendarPlan.prepare(managed[key], attrs)} end)

    declared =
      candidates
      |> Enum.flat_map(fn
        {_key, {:ok, plan}} -> [ManagedAccount.identity(plan.account_id)]
        {_key, {:error, _code}} -> []
      end)
      |> Enum.frequencies()

    candidates
    |> Map.new(fn {key, candidate} ->
      {key, allow_calendar(candidate, rows, declared)}
    end)
    |> enforce_calendar_total(length(rows))
  end

  defp allow_calendar({:ok, plan} = candidate, rows, declared) do
    id = plan.stored && plan.stored.id

    if declared[ManagedAccount.identity(plan.account_id)] > 1 or
         ManagedAccount.conflict?(rows, plan.account_id, id),
       do: {:error, :calendar_conflict},
       else: candidate
  end

  defp allow_calendar({:error, _code} = error, _rows, _declared), do: error

  defp enforce_calendar_total(candidates, current_total) do
    limit = AccountTotals.maximum(:calendar_integrations)
    creates = for {key, {:ok, %CalendarPlan{stored: nil}}} <- candidates, do: key

    if limit && current_total + length(creates) > limit do
      Enum.reduce(creates, candidates, &Map.put(&2, &1, {:error, :dependency_failed}))
    else
      candidates
    end
  end
end
