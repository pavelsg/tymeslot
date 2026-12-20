defmodule Tymeslot.Provisioning.Identity do
  @moduledoc """
  Read-only account and profile checks for an operator declaration.
  """
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Provisioning.{ClaimQueries, ClaimSchema, PreflightQueries, Profile}
  alias Tymeslot.Security.Password

  @doc "Allows a new claim or an existing claim for the same project, address and user."
  @spec ownership(String.t(), String.t(), UserSchema.t() | nil, [ClaimSchema.t()]) ::
          :ok | {:error, :account_claim_conflict}
  def ownership(_project, _email, _user, []), do: :ok

  def ownership(project, email, %UserSchema{id: id}, [
        %ClaimSchema{project_id: project, email: email, user_id: id}
      ]),
      do: :ok

  def ownership(_project, _email, _user, _claims), do: {:error, :account_claim_conflict}

  @doc "Requires the exact committed project binding for dependent reconciliation."
  @spec verify_bound_owner(String.t(), String.t(), pos_integer(), UserSchema.t() | nil) ::
          :ok | {:error, :account_claim_conflict | :concurrent_change}
  def verify_bound_owner(
        project,
        email,
        id,
        %UserSchema{
          id: id,
          email: current_email,
          deletion_scheduled_at: nil
        } = owner
      ) do
    if String.downcase(current_email) == email do
      claims = ClaimQueries.lookup([email], [id], lock: PreflightQueries.in_transaction?())

      case claims do
        [_binding] -> ownership(project, email, owner, claims)
        _missing_or_changed -> {:error, :account_claim_conflict}
      end
    else
      {:error, :concurrent_change}
    end
  end

  def verify_bound_owner(_project, _email, _id, _owner), do: {:error, :concurrent_change}

  @doc "Checks create-only credentials and the editable account fields."
  @spec account(UserSchema.t() | nil, map()) :: :ok | {:error, atom()}
  def account(%UserSchema{deletion_scheduled_at: %DateTime{}}, _attrs),
    do: {:error, :account_claim_conflict}

  def account(user, attrs) do
    cond do
      is_nil(user) and not Password.valid_encoded_hash?(attrs["password_hash"]) ->
        {:error, :initial_hash_required}

      UserSchema.provisioning_settings_changeset(user || %UserSchema{}, attrs).valid? ->
        :ok

      true ->
        {:error, :invalid_manifest}
    end
  end

  @doc "Checks the native booking profile fields and published username namespace."
  @spec profile(ProfileSchema.t() | nil, map(), map()) :: :ok | {:error, atom()}
  def profile(stored, attrs, username_counts) do
    profile = stored || %ProfileSchema{}

    with :ok <- username(profile, attrs["username"], username_counts) do
      Profile.validate_fields(stored, attrs)
    end
  end

  defp username(_profile, nil, _counts), do: :ok

  defp username(profile, candidate, counts) do
    if counts[String.downcase(String.trim(candidate))] > 1 do
      {:error, :username_conflict}
    else
      case Profiles.username_status(profile, candidate) do
        status when status in [:unchanged, :ok] -> :ok
        :taken -> {:error, :username_conflict}
        _invalid -> {:error, :invalid_manifest}
      end
    end
  end
end
