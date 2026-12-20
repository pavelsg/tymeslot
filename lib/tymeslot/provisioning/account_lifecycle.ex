defmodule Tymeslot.Provisioning.AccountLifecycle do
  @moduledoc """
  Reconciles one account and its booking profile after project-wide preflight.

  Provisioners lock the user, its claims and then the profile. Unique indexes
  arbitrate races on missing rows. Each account commits on its own so a later
  failure cannot hide an earlier successful account.
  """

  require Logger

  alias Ecto.Changeset
  alias Tymeslot.Auth.{UserQueries, UserSchema}

  alias Tymeslot.Provisioning.{
    ClaimQueries,
    ClaimSchema,
    Identity,
    PreflightQueries,
    Profile,
    Report
  }

  alias Tymeslot.Repo

  # Preflight passes the same snapshot to the identity and resource lifecycles.
  @type snapshot :: %{
          required(:user) => UserSchema.t() | nil,
          required(:claims) => [ClaimSchema.t()],
          required(:page_published) => boolean() | nil,
          optional(atom()) => term()
        }

  @doc "Predicts or applies identity and profile changes and reads the publication stamp."
  @spec reconcile(String.t(), String.t(), map(), snapshot(), Report.mode()) ::
          Report.account_result()
  def reconcile(project, email, declaration, snapshot, mode) do
    {result, _owner} = reconcile_with_owner(project, email, declaration, snapshot, mode)
    result
  end

  @doc "Includes the exact reconciled owner for dependent apply operations."
  @spec reconcile_with_owner(String.t(), String.t(), map(), snapshot(), Report.mode()) ::
          {Report.account_result(), pos_integer() | nil}
  def reconcile_with_owner(_project, _email, declaration, snapshot, :check) do
    {account, profile} = predictions(state(snapshot.user, snapshot.claims), declaration)
    {result(account, profile, snapshot.page_published), snapshot.user && snapshot.user.id}
  end

  def reconcile_with_owner(project, email, declaration, snapshot, :apply) do
    previous = state(snapshot.user, snapshot.claims)
    transaction = transact(project, email, declaration, previous)
    settle(transaction, project, email, declaration, snapshot)
  end

  defp transact(project, email, declaration, previous) do
    Repo.transaction(fn -> reconcile_locked(project, email, declaration, previous) end)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      # The callback returned successfully or could not start. If COMMIT
      # lost its reply, a matching row cannot distinguish us from a retry.
      log_failure("Provisioned identity commit could not be confirmed", error)
      {:error, {"account", :outcome_unknown}}
  end

  defp reconcile_locked(project, email, declaration, previous) do
    user = PreflightQueries.lock_user(email)
    claims = ClaimQueries.lookup([email], user_ids(user), lock: true)
    profile = user && PreflightQueries.lock_profile(user.id)
    current = %{user: user, claims: claims, profile: profile}

    case apply_locked(project, email, declaration, previous, current) do
      {:ok, {user_id, account, profile, invalidate?}} ->
        {user_id, account, profile, invalidate?, PreflightQueries.page_published?(user_id)}

      {:error, reason} ->
        Repo.rollback(reason)
    end
  rescue
    error in [DBConnection.ConnectionError, Ecto.ConstraintError, Postgrex.Error] ->
      log_failure("Provisioned identity transaction rolled back", error)
      Repo.rollback({"account", :dependency_failed})
  end

  defp log_failure(message, error), do: Logger.warning(message, error_type: error.__struct__)

  defp state(user, claims), do: %{user: user, claims: claims, profile: user && user.profile}
  defp user_ids(nil), do: []
  defp user_ids(user), do: [user.id]

  defp apply_locked(project, email, declaration, previous, current) do
    with :ok <- allow_claim(project, email, current),
         :ok <- compare(previous, current, declaration) do
      write_account(project, email, declaration, current)
    end
  end

  # With READ COMMITTED, a winner can become visible in the claim query
  # after the user lookup missed its uncommitted insert. Reread the complete
  # binding outside the transaction before declaring a converged retry.
  defp allow_claim(project, email, %{
         user: nil,
         claims: [%ClaimSchema{project_id: project, email: email, user_id: id}]
       })
       when is_integer(id),
       do: {:error, :account_race}

  defp allow_claim(project, email, %{user: user, claims: claims}) do
    with :ok <- Identity.ownership(project, email, user, claims),
         :ok <- available_user(user) do
      :ok
    else
      {:error, code} -> {:error, {"account", code}}
    end
  end

  defp available_user(%UserSchema{deletion_scheduled_at: %DateTime{}}),
    do: {:error, :account_claim_conflict}

  defp available_user(_user), do: :ok

  defp compare(previous, current, declaration) do
    case predictions(current, declaration) do
      {:unchanged, :unchanged} ->
        # A concurrent same-project apply can already have committed every
        # requested value. Never treat a different binding as that retry.
        if previous.user == nil or user_ids(previous.user) == user_ids(current.user),
          do: :ok,
          else: {:error, {"account", :concurrent_change}}

      _outcomes ->
        compare_fields(previous, current, declaration)
    end
  end

  defp compare_fields(previous, current, declaration) do
    profile_attrs = Map.get(declaration, "profile", %{})

    cond do
      user_ids(previous.user) != user_ids(current.user) ->
        {:error, {"account", :concurrent_change}}

      managed_account(previous.user, declaration) != managed_account(current.user, declaration) ->
        {:error, {"account", :concurrent_change}}

      Profile.managed_values(previous.profile, profile_attrs) !=
          Profile.managed_values(current.profile, profile_attrs) ->
        {:error, {"profile", :concurrent_change}}

      true ->
        :ok
    end
  end

  defp managed_account(nil, _declaration), do: %{}

  defp managed_account(user, declaration) do
    for field <- [:name, :locale],
        Map.has_key?(Map.get(declaration, "account", %{}), Atom.to_string(field)),
        into: %{},
        do: {field, Map.fetch!(user, field)}
  end

  defp write_account(project, email, declaration, current) do
    {account, _profile} = predictions(current, declaration)
    attrs = Map.get(declaration, "account", %{})

    with {:ok, user} <- save_user(current.user, email, attrs),
         :ok <- save_claim(project, email, user.id, current.claims),
         {:ok, profile, availability_changed?} <-
           save_profile(user, current.profile, Map.get(declaration, "profile", %{})) do
      {:ok, {user.id, applied_status(account), profile, availability_changed?}}
    end
  end

  defp save_user(nil, email, attrs) do
    case UserQueries.create_provisioned_user(email, attrs) do
      {:error, %Changeset{} = changeset} ->
        classify_insert_error(changeset)

      result ->
        result
    end
  end

  defp save_user(user, _email, attrs) do
    case UserQueries.update_provisioned_user(user, attrs) do
      {:ok, updated} -> {:ok, updated}
      {:error, _changeset} -> {:error, {"account", :invalid_manifest}}
    end
  end

  defp classify_insert_error(changeset) do
    cond do
      unique_error?(changeset) -> {:error, :account_race}
      changeset.errors[:password_hash] -> {:error, {"account", :initial_hash_required}}
      true -> {:error, {"account", :invalid_manifest}}
    end
  end

  defp save_claim(project, email, user_id, []) do
    case ClaimQueries.insert(project, email, user_id) do
      {:ok, _claim} ->
        :ok

      {:error, %Changeset{} = changeset} ->
        if unique_error?(changeset),
          do: {:error, :account_race},
          else: {:error, {"account", :account_claim_conflict}}
    end
  end

  defp save_claim(_project, _email, _user_id, [_claim]), do: :ok

  defp unique_error?(changeset) do
    Enum.any?(changeset.errors, fn {_field, {_message, opts}} -> opts[:constraint] == :unique end)
  end

  defp save_profile(user, profile, attrs) do
    case Profile.apply(user, profile, attrs) do
      {:ok, _status, _invalidate?} = result -> result
      {:error, code} -> {:error, {"profile", code}}
    end
  end

  defp predictions(%{user: nil}, _declaration), do: {:would_create, :would_create}

  defp predictions(current, declaration) do
    changes =
      UserSchema.provisioning_settings_changeset(
        current.user,
        Map.get(declaration, "account", %{})
      )

    account =
      if current.claims == [] or map_size(changes.changes) > 0,
        do: :would_update,
        else: :unchanged

    profile =
      cond do
        current.profile == nil -> :would_create
        Profile.changed?(current.profile, Map.get(declaration, "profile", %{})) -> :would_update
        true -> :unchanged
      end

    {account, profile}
  end

  defp applied_status(:would_create), do: :created
  defp applied_status(:would_update), do: :updated
  defp applied_status(:unchanged), do: :unchanged

  defp settle(
         {:ok, {user_id, account, profile, invalidate?, published}},
         _project,
         _email,
         _declaration,
         _snapshot
       ) do
    Profile.after_commit(user_id, invalidate?)
    {result(account, profile, published), user_id}
  end

  defp settle({:error, :account_race}, project, email, declaration, snapshot) do
    user = latest_user(email)
    claims = ClaimQueries.lookup([email], user_ids(user))
    current = state(user, claims)

    with :ok <- allow_claim(project, email, current),
         true <- snapshot.user == nil or user_ids(snapshot.user) == user_ids(user),
         {:unchanged, :unchanged} <- predictions(current, declaration) do
      {result(:unchanged, :unchanged, publication(user)), user.id}
    else
      {:error, {"account", code}} ->
        {result({:failed, code}, :blocked, publication(user)), nil}

      _drift ->
        {result({:failed, :concurrent_change}, :blocked, publication(user)), nil}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      log_failure("Could not reread a raced provisioning claim", error)
      {result({:failed, :dependency_failed}, :blocked, snapshot.page_published), nil}
  end

  defp settle({:error, {"account", code}}, _project, email, _declaration, snapshot),
    do: {result({:failed, code}, :blocked, current_publication(email, snapshot)), nil}

  defp settle({:error, {"profile", code}}, _project, email, _declaration, snapshot),
    do: {result(:blocked, {:failed, code}, current_publication(email, snapshot)), nil}

  defp settle({:error, :rollback}, project, email, declaration, snapshot),
    do: settle({:error, {"account", :dependency_failed}}, project, email, declaration, snapshot)

  defp current_publication(email, snapshot) do
    publication(latest_user(email))
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      log_failure("Could not reread provisioning publication state", error)
      snapshot.page_published
  end

  defp latest_user(email), do: Map.get(PreflightQueries.users_by_email([email]), email)
  defp publication(nil), do: nil
  defp publication(user), do: not is_nil(user.profile && user.profile.booking_page_published_at)

  defp result(account, profile, published) do
    %{resources: %{"account" => account, "profile" => profile}, page_published: published}
  end
end
