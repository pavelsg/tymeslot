defmodule Tymeslot.EmailSending.ProvisioningWrites do
  @moduledoc """
  Trusted release operations for an explicitly claimed user's SMTP identity.

  The caller establishes the project ownership guard. The native SMTP test
  uses the verified account's email and runs outside a database transaction.
  Writes recheck the project binding and account inside a short transaction.
  """

  require Logger

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending

  alias Tymeslot.EmailSending.{
    IdentityLifecycle,
    SendingIdentityQueries,
    SendingIdentitySchema,
    Settings,
    Transport
  }

  alias Tymeslot.Repo

  @type owner_guard :: (UserSchema.t() ->
                          :ok | {:error, :account_claim_conflict | :concurrent_change})
  @type error ::
          :account_claim_conflict
          | :concurrent_change
          | :dependency_failed
          | :invalid_manifest
          | :outcome_unknown
          | :smtp_feature_disabled
          | :smtp_test_failed
  @type result :: {:ok, Settings.t()} | {:error, error()}

  @doc "Tests a candidate and saves it only for the same verified owner and revision."
  @spec test_and_save(pos_integer(), map(), :new | Settings.version(), owner_guard()) :: result()
  def test_and_save(user_id, attrs, expected_version, owner_guard) do
    with :ok <- require_top_level(),
         {:ok, settings} <- IdentityLifecycle.load_revision(user_id, expected_version),
         {:ok, changeset, candidate} <- candidate(settings, attrs),
         :ok <- require_access(user_id, true),
         {:ok, user} <- read_owner(UserQueries.get_user(user_id), owner_guard),
         :ok <- verify_email(user),
         :ok <- send_test(user, candidate),
         :ok <- require_access(user_id, true) do
      write(user_id, owner_guard, fn locked ->
        with :ok <- require_deployment(true),
             :ok <- verify_test_recipient(locked, user),
             {:ok, _settings} <- IdentityLifecycle.load_revision(user_id, expected_version) do
          IdentityLifecycle.save_tested(user_id, settings, changeset)
        end
      end)
    else
      {:error, :stale} -> {:error, :concurrent_change}
      {:error, _code} = error -> error
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      log_failure("Could not prepare provisioned SMTP test", user_id, error)
      {:error, :dependency_failed}
  end

  @doc "Applies a guarded activation change, leaving an already matching row intact."
  @spec set_enabled(pos_integer(), Settings.version(), boolean(), owner_guard()) :: result()
  def set_enabled(user_id, expected_version, enabled, owner_guard) do
    with :ok <- require_top_level(),
         :ok <- require_access(user_id, enabled) do
      write(user_id, owner_guard, fn user ->
        with :ok <- require_deployment(enabled),
             {:ok, settings} <- IdentityLifecycle.load_revision(user_id, expected_version),
             :ok <- verify_activation(user, settings, enabled) do
          if settings.enabled == enabled,
            do: {:ok, settings},
            else: IdentityLifecycle.set_enabled(settings, enabled)
        end
      end)
    end
  end

  defp candidate(settings, attrs) do
    changeset = SendingIdentitySchema.changeset(settings, attrs)

    case Changeset.apply_action(changeset, :validate) do
      {:ok, candidate} -> {:ok, changeset, candidate}
      {:error, _invalid} -> {:error, :invalid_manifest}
    end
  end

  defp require_top_level do
    if SendingIdentityQueries.in_transaction?(), do: {:error, :dependency_failed}, else: :ok
  end

  defp require_access(_user_id, false), do: :ok

  defp require_access(user_id, true) do
    case IdentityLifecycle.access(user_id) do
      :ok -> :ok
      :refused -> {:error, :smtp_feature_disabled}
      {:error, _reason} -> {:error, :dependency_failed}
    end
  end

  defp require_deployment(false), do: :ok

  defp require_deployment(true) do
    if EmailSending.deployment_enabled?(), do: :ok, else: {:error, :smtp_feature_disabled}
  end

  defp read_owner({:ok, %UserSchema{deletion_scheduled_at: nil} = owner}, owner_guard) do
    case owner_guard.(owner) do
      :ok -> {:ok, owner}
      {:error, code} when code in [:account_claim_conflict, :concurrent_change] -> {:error, code}
      _unexpected -> {:error, :dependency_failed}
    end
  end

  defp read_owner(_unavailable, _owner_guard), do: {:error, :concurrent_change}

  defp verify_email(%UserSchema{email: email, verified_at: %DateTime{}})
       when is_binary(email) and email != "",
       do: :ok

  defp verify_email(_unverified), do: {:error, :smtp_test_failed}

  # A verified address is the only permitted recipient. An intervening email
  # or verification change invalidates the test, even if the SMTP row did not
  # change and the account is still bound to the project.
  defp verify_test_recipient(%{email: email, verified_at: verified_at}, %{
         email: email,
         verified_at: verified_at
       }),
       do: :ok

  defp verify_test_recipient(_locked, _tested), do: {:error, :concurrent_change}

  defp verify_activation(_owner, _settings, false), do: :ok

  defp verify_activation(owner, settings, true) do
    with :ok <- verify_email(owner),
         :ok <- IdentityLifecycle.tested(settings),
         {:ok, _credentials} <- IdentityLifecycle.transport_credentials(settings) do
      :ok
    else
      {:error, _reason} -> {:error, :smtp_test_failed}
    end
  end

  defp send_test(user, candidate) do
    case IdentityLifecycle.test_candidate(user, candidate, &Transport.deliver_classified/2) do
      {:ok, :accepted} ->
        :ok

      {:error, reason} when reason in [:ambiguous_timeout, :ambiguous_disconnect] ->
        {:error, :outcome_unknown}

      {:error, :feature_disabled} ->
        {:error, :smtp_feature_disabled}

      {:error, reason} when reason in [:rate_limited, :connection_unavailable] ->
        {:error, :dependency_failed}

      {:error, _definite_failure} ->
        {:error, :smtp_test_failed}
    end
  end

  defp write(user_id, owner_guard, persist) do
    case Repo.transaction(fn -> write_locked(user_id, owner_guard, persist) end) do
      {:ok, saved} -> {:ok, Settings.from_schema(saved)}
      {:error, :rollback} -> {:error, :dependency_failed}
      {:error, _code} = error -> error
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      log_failure("Provisioned SMTP commit outcome is unknown", user_id, error)
      {:error, :outcome_unknown}
  end

  defp write_locked(user_id, owner_guard, persist) do
    with {:ok, owner} <- read_owner(UserQueries.get_user_for_no_key_update(user_id), owner_guard),
         {:ok, saved} <- persist.(owner) do
      saved
    else
      {:error, :stale} ->
        Repo.rollback(:concurrent_change)

      {:error, code}
      when code in [
             :account_claim_conflict,
             :concurrent_change,
             :smtp_feature_disabled,
             :smtp_test_failed
           ] ->
        Repo.rollback(code)

      {:error, _reason} ->
        Repo.rollback(:dependency_failed)
    end
  rescue
    error in [DBConnection.ConnectionError, Ecto.ConstraintError, Postgrex.Error] ->
      log_failure("Provisioned SMTP write rolled back", user_id, error)
      Repo.rollback(:dependency_failed)
  end

  defp log_failure(message, user_id, error) do
    Logger.warning(message, user_id: user_id, error_type: error.__struct__)
  end
end
