defmodule Tymeslot.Provisioning.CalendarLifecycle do
  @moduledoc """
  Reconciles one managed calendar after the account's project binding commits.
  A changed connection or selection is verified outside the write transaction.
  """

  require Logger

  alias Tymeslot.Integrations.Calendar.{
    CalendarIntegrationQueries,
    ManagedAccount,
    ProvisioningDiscovery,
    ProvisioningWrites
  }

  alias Tymeslot.Provisioning.{CalendarPlan, Identity, PreflightQueries, Report}

  @doc """
  Predicts or applies a managed calendar change for the bound owner. Both
  modes report a known reauthentication requirement for a calendar that
  would stay active without a credential change.
  """
  @spec reconcile(
          {String.t(), String.t(), pos_integer() | nil},
          String.t(),
          CalendarPlan.t(),
          Report.mode()
        ) ::
          Report.outcome()
  def reconcile(_owner, _key, %CalendarPlan{} = plan, :check) do
    case ProvisioningWrites.validate_reauthentication(plan.stored, plan.attrs) do
      :ok -> prediction(plan)
      {:error, code} -> {:failed, code}
    end
  end

  def reconcile({_project, _email, nil}, _key, %CalendarPlan{}, :apply), do: :blocked

  def reconcile({project, email, user_id}, key, %CalendarPlan{} = plan, :apply) do
    guard_owner = &Identity.verify_bound_owner(project, email, user_id, &1)

    with :ok <- guard_owner.(PreflightQueries.users_by_email([email])[email]),
         :ok <- confirm_snapshot(user_id, key, plan),
         {:ok, attrs} <- verified_attrs(user_id, plan) do
      apply_plan(user_id, key, plan, attrs, guard_owner)
    else
      {:error, code} -> {:failed, code}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Could not read provisioned calendar state",
        user_id: user_id,
        error_type: error.__struct__
      )

      {:failed, :dependency_failed}
  end

  defp prediction(%CalendarPlan{stored: nil}), do: {:deferred, :would_create}

  defp prediction(%CalendarPlan{verify: nil, attrs: attrs}) when map_size(attrs) == 0,
    do: :unchanged

  defp prediction(%CalendarPlan{verify: nil}), do: :would_update
  defp prediction(%CalendarPlan{}), do: {:deferred, :would_update}

  defp confirm_snapshot(user_id, key, plan) do
    rows = CalendarIntegrationQueries.list_all_for_user_encrypted(user_id)
    current = Enum.find(rows, &(&1.managed_key == key))

    cond do
      not ProvisioningWrites.matches_snapshot?(plan.stored, current) ->
        {:error, :concurrent_change}

      ManagedAccount.conflict?(rows, plan.account_id, current && current.id) ->
        {:error, :calendar_conflict}

      true ->
        with :ok <- ProvisioningWrites.validate_account_move(current, plan.account_id),
             do: ProvisioningWrites.validate_reauthentication(current, plan.attrs)
    end
  end

  defp verified_attrs(_user_id, %CalendarPlan{verify: nil, attrs: attrs}), do: {:ok, attrs}

  defp verified_attrs(user_id, %CalendarPlan{verify: :subscription, attrs: attrs}) do
    with :ok <- ProvisioningDiscovery.verify_subscription(user_id, attrs.subscription_url),
         do: {:ok, attrs}
  end

  defp verified_attrs(user_id, %CalendarPlan{verify: {connection, selection}} = plan) do
    with {:ok, discovered} <-
           ProvisioningDiscovery.verify(
             user_id,
             connection,
             selection,
             existing_calendars(plan)
           ) do
      {:ok, Map.merge(plan.attrs, discovered)}
    end
  end

  defp existing_calendars(%CalendarPlan{stored: nil}), do: nil

  defp existing_calendars(%CalendarPlan{stored: stored, account_id: account_id}) do
    if ManagedAccount.replacement?(stored, account_id), do: nil, else: stored.calendar_list
  end

  defp apply_plan(_user_id, _key, _plan, attrs, _guard_owner) when map_size(attrs) == 0,
    do: :unchanged

  defp apply_plan(user_id, key, plan, attrs, guard_owner) do
    case ProvisioningWrites.apply(
           user_id,
           key,
           plan.stored,
           plan.account_id,
           guard_owner,
           fn _stored -> {:ok, attrs} end
         ) do
      {:ok, status} -> status
      {:error, {:committed, code}} -> {:failed_after_commit, code}
      {:error, code} -> {:failed, code}
    end
  end
end
