defmodule Tymeslot.Provisioning.SmtpLifecycle do
  @moduledoc """
  Reconciles custom SMTP for an account already bound to the project.

  Preflight captures the owner's sending identity revision. Apply carries
  that revision and the committed owner binding into the native SMTP
  lifecycle. A tested save and an activation can commit independently.
  """

  require Logger

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{IdentityLifecycle, ProvisioningCandidate, Settings}
  alias Tymeslot.Provisioning.{ClaimQueries, Identity, PreflightQueries, Report}

  @doc "Predicts or applies the SMTP changes prepared during preflight."
  @spec reconcile(
          String.t(),
          String.t(),
          pos_integer() | nil,
          ProvisioningCandidate.t(),
          Report.mode()
        ) :: Report.outcome()
  def reconcile(_project, _email, _user_id, %ProvisioningCandidate{test?: true} = plan, :check),
    do: {:deferred, prediction(plan)}

  def reconcile(
        _project,
        _email,
        _user_id,
        %ProvisioningCandidate{activation_changed?: true},
        :check
      ),
      do: :would_update

  def reconcile(_project, _email, _user_id, %ProvisioningCandidate{}, :check), do: :unchanged
  def reconcile(_project, _email, nil, %ProvisioningCandidate{}, :apply), do: :blocked

  def reconcile(project, email, user_id, %ProvisioningCandidate{} = plan, :apply) do
    guard_owner = fn owner -> verify_owner(project, email, user_id, owner) end

    cond do
      plan.test? -> test_and_apply(user_id, plan, guard_owner)
      plan.activation_changed? -> set_enabled(user_id, plan, guard_owner)
      true -> verify_unchanged(user_id, email, plan.expected_version, guard_owner)
    end
  end

  defp prediction(%{expected_version: :new}), do: :would_create
  defp prediction(_plan), do: :would_update

  defp verify_owner(
         project,
         email,
         user_id,
         %UserSchema{
           id: user_id,
           email: current_email,
           deletion_scheduled_at: nil
         } = owner
       ) do
    if String.downcase(current_email) == email do
      claims = ClaimQueries.lookup([email], [user_id], lock: PreflightQueries.in_transaction?())

      case claims do
        [_binding] -> Identity.ownership(project, email, owner, claims)
        _changed -> {:error, :account_claim_conflict}
      end
    else
      {:error, :concurrent_change}
    end
  end

  defp verify_owner(_project, _email, _user_id, _owner), do: {:error, :concurrent_change}

  defp test_and_apply(user_id, plan, verify_owner) do
    case EmailSending.provision_test_and_save(
           user_id,
           plan.attrs,
           plan.expected_version,
           verify_owner
         ) do
      {:ok, saved} -> finish_tested_save(user_id, plan, saved, verify_owner)
      {:error, code} -> {:failed, code}
    end
  end

  defp finish_tested_save(user_id, plan, saved, verify_owner) do
    status = if plan.expected_version == :new, do: :created, else: :updated

    if saved.enabled == plan.enabled do
      status
    else
      case EmailSending.provision_set_enabled(
             user_id,
             Settings.version(saved),
             plan.enabled,
             verify_owner
           ) do
        {:ok, _settings} -> status
        {:error, code} -> {:failed_after_commit, code}
      end
    end
  end

  defp set_enabled(user_id, plan, verify_owner) do
    case EmailSending.provision_set_enabled(
           user_id,
           plan.expected_version,
           plan.enabled,
           verify_owner
         ) do
      {:ok, _settings} -> :updated
      {:error, code} -> {:failed, code}
    end
  end

  defp verify_unchanged(user_id, email, version, verify_owner) do
    with :ok <- verify_owner.(PreflightQueries.users_by_email([email])[email]),
         {:ok, _row} <- IdentityLifecycle.load_revision(user_id, version) do
      :unchanged
    else
      {:error, :stale} -> {:failed, :concurrent_change}
      {:error, code} -> {:failed, code}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Could not confirm unchanged provisioned SMTP settings",
        user_id: user_id,
        error_type: error.__struct__
      )

      {:failed, :dependency_failed}
  end
end
