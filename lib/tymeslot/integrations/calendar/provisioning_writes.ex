defmodule Tymeslot.Integrations.Calendar.ProvisioningWrites do
  @moduledoc """
  Commits a verified calendar candidate under the native calendar locks.

  The caller supplies the operator's owner guard and preflight snapshot.
  Complete all provider requests before calling this module.
  """

  require Logger

  alias Ecto.Changeset
  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Auth.{UserQueries, UserSchema}
  alias Tymeslot.Availability

  alias Tymeslot.Integrations.Calendar.{
    Blocking,
    BookingEligibility,
    CalendarEntry,
    CalendarIntegrationLockQueries,
    CalendarIntegrationQueries,
    CalendarIntegrationSchema,
    CalendarManagedIntegrationQueries,
    Connection,
    Defaults,
    ManagedAccount,
    PrimaryElection,
    ProvisioningDiscovery,
    Selection
  }

  alias Tymeslot.Integrations.HealthCheck.UserRecovery
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Repo
  alias Tymeslot.Utils.UriUtils
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  # Ignore timestamps, appearance and sync bookkeeping: none affects the
  # candidate or the choices it must preserve. A ciphertext change can mean
  # an edit or a concurrent key rotation; either warrants a fresh read.
  @managed_fields ~w(id user_id managed_key provider provider_account_id name base_url
                      username_encrypted password_encrypted subscription_url_encrypted is_active verify_ssl
                      calendar_paths calendar_list default_booking_calendar_id)a
  @editable_fields ~w(name base_url username password is_active provider_account_id
                       calendar_paths calendar_list)a
  @subscription_fields ~w(name base_url subscription_url is_active provider_account_id)a
  @new_subscription_fields @subscription_fields ++
                             ~w(provider calendar_list calendar_paths all_events_busy)a
  @connection_fields [:base_url, :username, :password]
  @max_id 9_223_372_036_854_775_807
  @typep row :: CalendarIntegrationSchema.t()
  @typep error ::
           :account_claim_conflict
           | :calendar_conflict
           | :calendar_reauth_required
           | :calendar_test_failed
           | :concurrent_change
           | :dependency_failed
           | :invalid_manifest
           | :outcome_unknown
  @typep build :: (row() | nil -> {:ok, map()} | {:error, error()})
  @typep guard_owner :: (UserSchema.t() -> :ok | {:error, error()})

  @doc "Checks managed fields and native selection for a change since preflight."
  @spec matches_snapshot?(row() | nil, row() | nil) :: boolean()
  def matches_snapshot?(nil, nil), do: true

  def matches_snapshot?(
        %CalendarIntegrationSchema{} = expected,
        %CalendarIntegrationSchema{} = current
      ),
      do: Map.take(expected, @managed_fields) == Map.take(current, @managed_fields)

  def matches_snapshot?(_expected, _current), do: false

  @doc """
  Refuses a declared active state for a flagged calendar unless the caller
  supplies a changed credential. A pause can retain the flag. Apply checks
  the live row again because the flag can change after planning.
  """
  @spec validate_reauthentication(row() | nil, map()) :: :ok | {:error, :calendar_reauth_required}
  def validate_reauthentication(%CalendarIntegrationSchema{needs_reauth: true} = row, attrs) do
    active? = Map.get(attrs, :is_active, row.is_active)

    credential_changed? =
      Enum.any?([:username, :password, :subscription_url], &Map.has_key?(attrs, &1))

    if active? and not credential_changed?, do: {:error, :calendar_reauth_required}, else: :ok
  end

  def validate_reauthentication(_row, _attrs), do: :ok

  @doc "Checks that a selection on the same account keeps its existing booking calendars."
  @spec validate_held_paths(row() | nil, [String.t()], String.t()) ::
          :ok | {:error, :calendar_test_failed}
  def validate_held_paths(nil, _paths, _account_id), do: :ok

  def validate_held_paths(integration, paths, account_id) do
    if ManagedAccount.replacement?(integration, account_id),
      do: :ok,
      else: require_held_paths(held_ids(integration), paths, integration.base_url)
  end

  @doc "Allows a replacement only for a consistent, idle, paused integration."
  @spec validate_account_move(row() | nil, ManagedAccount.target()) ::
          :ok | {:error, :calendar_conflict}
  def validate_account_move(row, account_id) do
    cond do
      not ManagedAccount.consistent?(row) ->
        {:error, :calendar_conflict}

      ManagedAccount.replacement?(row, account_id) ->
        CalendarManagedIntegrationQueries.validate_replacement(row)

      true ->
        :ok
    end
  end

  @doc """
  Checks the owner, revision and account uniqueness and stores one managed integration.

  The operator key is immutable and never comes from the editable attributes.
  The build callback is a local operation of the locked row. The same
  revision check also guards an unchanged run. Run outside a transaction so
  cache invalidation and recovery jobs happen after the database commit.
  """
  @spec apply(
          pos_integer(),
          String.t(),
          row() | nil,
          ManagedAccount.target(),
          guard_owner(),
          build()
        ) ::
          {:ok, :created | :updated | :unchanged}
          | {:error, error() | {:committed, error()}}
  def apply(user_id, key, expected, account_id, owner_guard, build)
      when user_id in 1..@max_id and is_binary(key) and
             is_function(owner_guard, 1) and is_function(build, 1) do
    cond do
      CalendarIntegrationLockQueries.in_transaction?() ->
        {:error, :dependency_failed}

      !valid_target?(key, account_id) ->
        {:error, :invalid_manifest}

      true ->
        user_id
        |> write(key, expected, account_id, owner_guard, build)
        |> after_commit()
    end
  end

  def apply(_user_id, _key, _expected, _account_id, _guard, _build),
    do: {:error, :invalid_manifest}

  defp valid_target?(key, {:ics_url, _digest} = target),
    do: valid_key?(key) and ManagedAccount.identity(target) != nil

  defp valid_target?(key, account_id) when is_binary(account_id) do
    valid_key?(key) and String.valid?(account_id) and String.length(account_id) in 1..255 and
      ManagedAccount.identity(account_id) != nil
  end

  defp valid_target?(_key, _account_id), do: false

  defp valid_key?(key),
    do: byte_size(key) in 1..255 and Regex.match?(~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/, key)

  defp write(user_id, key, expected, account_id, owner_guard, build) do
    Repo.transaction(fn ->
      reconcile_locked(user_id, key, expected, account_id, owner_guard, build)
    end)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      log_failure("Managed calendar commit could not be confirmed", user_id, error)
      {:error, :outcome_unknown}
  end

  defp reconcile_locked(user_id, key, expected, account_id, owner_guard, build) do
    with :ok <-
           CalendarManagedIntegrationQueries.lock_cache(
             expected,
             ManagedAccount.replacement?(expected, account_id)
           ),
         {:ok, %UserSchema{deletion_scheduled_at: nil} = owner} <-
           UserQueries.get_user_for_no_key_update(user_id),
         :ok <- owner_guard.(owner),
         :ok <- CalendarIntegrationLockQueries.lock_user_profile_and_integrations(user_id) do
      write_locked(user_id, key, expected, account_id, build)
    else
      {:error, reason} -> Repo.rollback(write_error(reason))
      _owner_unavailable -> Repo.rollback(:concurrent_change)
    end
  rescue
    error in [DBConnection.ConnectionError, Ecto.ConstraintError, Postgrex.Error] ->
      log_failure("Managed calendar write rolled back", user_id, error)
      Repo.rollback(:dependency_failed)
  end

  defp write_locked(user_id, key, expected, account_id, build) do
    rows = CalendarIntegrationQueries.list_all_for_user_encrypted(user_id)
    current = Enum.find(rows, &(&1.managed_key == key))

    with :ok <- verify_target(rows, expected, current, account_id),
         {:ok, attrs} <- build.(current),
         :ok <- validate_attrs(current, attrs, account_id),
         :ok <- validate_reauthentication(current, attrs),
         {:ok, result} <-
           persist(current, %{user_id: user_id, key: key, attrs: attrs, target: account_id}) do
      result
    else
      {:error, reason} -> Repo.rollback(write_error(reason))
    end
  end

  defp verify_target(rows, expected, current, account_id) do
    cond do
      !matches_snapshot?(expected, current) ->
        {:error, :concurrent_change}

      ManagedAccount.conflict?(rows, account_id, current && current.id) ->
        {:error, :calendar_conflict}

      true ->
        validate_account_move(current, account_id)
    end
  end

  defp validate_attrs(current, attrs, {:ics_url, digest} = target)
       when is_non_struct_map(attrs) do
    current_account_id = current && current.provider_account_id
    fields = if current, do: @subscription_fields, else: @new_subscription_fields
    provider = if current, do: current.provider, else: attrs[:provider]

    if provider == "ics_url" and Enum.all?(Map.keys(attrs), &(&1 in fields)) and
         Map.get(attrs, :provider_account_id, current_account_id) == digest and
         ManagedAccount.connection_matches?(current, attrs, target),
       do: :ok,
       else: {:error, :invalid_manifest}
  end

  defp validate_attrs(current, attrs, account_id)
       when is_non_struct_map(attrs) and is_binary(account_id) do
    current_account_id = current && current.provider_account_id
    supplied_id = Map.get(attrs, :provider_account_id, current_account_id)

    if Enum.all?(Map.keys(attrs), &(&1 in @editable_fields)) and
         ManagedAccount.identity(supplied_id) == ManagedAccount.identity(account_id) and
         ManagedAccount.connection_matches?(current, attrs, account_id) and
         (not ManagedAccount.replacement?(current, account_id) or
            Map.has_key?(attrs, :calendar_list)) do
      :ok
    else
      {:error, :invalid_manifest}
    end
  end

  defp validate_attrs(_current, _attrs, _account_id), do: {:error, :invalid_manifest}

  defp persist(%CalendarIntegrationSchema{} = current, %{attrs: attrs}) when map_size(attrs) == 0,
    do: {:ok, {:unchanged, current, false, false}}

  defp persist(nil, %{user_id: user_id, key: key, attrs: attrs, target: {:ics_url, _digest}}) do
    with :ok <- AccountTotals.check(:calendar_integrations, user_id),
         {:ok, saved} <-
           CalendarManagedIntegrationQueries.insert(Map.put(attrs, :user_id, user_id), key) do
      {:ok, {:created, saved, false, false}}
    end
  end

  defp persist(%CalendarIntegrationSchema{} = current, %{
         attrs: attrs,
         target: {:ics_url, _digest} = target
       }) do
    replacement? = ManagedAccount.replacement?(current, target)

    with :ok <- CalendarManagedIntegrationQueries.clear_events(current.id, replacement?),
         {:ok, saved} <-
           CalendarManagedIntegrationQueries.update(current, attrs, replacement?, replacement?) do
      {:ok, {:updated, saved, replacement?, !current.is_active and saved.is_active}}
    end
  end

  defp persist(nil, %{user_id: user_id, key: key, attrs: attrs}) do
    with :ok <- AccountTotals.check(:calendar_integrations, user_id),
         {:ok, prepared} <- prepare_selection(%CalendarIntegrationSchema{user_id: user_id}, attrs),
         {:ok, saved} <-
           CalendarManagedIntegrationQueries.insert(Map.put(prepared, :user_id, user_id), key),
         {:ok, saved} <- Defaults.ensure_default_booking_calendar(saved) do
      PrimaryElection.adopt_if_vacant(saved)
      {:ok, {:created, saved, false, false}}
    end
  end

  defp persist(%CalendarIntegrationSchema{} = current, %{attrs: attrs}) do
    account_id = Map.get(attrs, :provider_account_id, current.provider_account_id)
    account_changed? = ManagedAccount.replacement?(current, account_id)

    selection_source =
      if account_changed?,
        do: %{current | default_booking_calendar_id: nil, calendar_list: [], calendar_paths: []},
        else: current

    with {:ok, prepared} <- prepare_selection(selection_source, attrs),
         reconnected? = reconnected?(current, prepared),
         :ok <- CalendarManagedIntegrationQueries.clear_events(current.id, account_changed?),
         {:ok, saved} <-
           CalendarManagedIntegrationQueries.update(
             current,
             prepared,
             reconnected?,
             account_changed?
           ),
         {:ok, saved} <- ensure_moved_default(saved, account_changed?) do
      maybe_rebalance(current, saved, prepared)
      resumed? = !current.is_active and saved.is_active
      {:ok, {:updated, saved, reconnected?, resumed?}}
    end
  end

  defp ensure_moved_default(saved, true), do: Defaults.ensure_default_booking_calendar(saved)
  defp ensure_moved_default(saved, false), do: {:ok, saved}

  defp reconnected?(current, attrs) do
    Enum.any?(@connection_fields, &Map.has_key?(attrs, &1)) or
      (current.needs_reauth and Map.has_key?(attrs, :calendar_list))
  end

  defp prepare_selection(current, %{calendar_list: [_entry | _rest] = calendars} = attrs) do
    held = held_ids(current)
    list = Selection.carry_blocking_choices(calendars, current.calendar_list)
    planned = struct(current, Map.merge(attrs, Selection.calendar_list_attrs(list)))
    booking_ids = held ++ Blocking.default_booking_ids(planned)

    # Persist provider IDs as discovered. Existing booking references keep
    # their spelling and must still match under the native resolver.
    with :ok <- require_held_paths(held, selected_writable_paths(list), nil),
         [_path | _rest] <- planned.calendar_paths do
      list =
        Enum.map(list, fn entry ->
          if entry_in_paths?(entry, booking_ids),
            do: %{entry | blocks_availability: true},
            else: entry
        end)

      {:ok, Map.merge(attrs, Selection.calendar_list_attrs(list))}
    else
      _invalid_selection -> {:error, :calendar_test_failed}
    end
  end

  defp prepare_selection(%{id: nil}, _attrs), do: {:error, :calendar_test_failed}

  defp prepare_selection(_current, attrs) do
    if Map.has_key?(attrs, :calendar_paths) or Map.has_key?(attrs, :calendar_list),
      do: {:error, :calendar_test_failed},
      else: {:ok, attrs}
  end

  defp held_ids(%CalendarIntegrationSchema{id: id, user_id: user_id} = row) when is_integer(id) do
    user_id
    |> Blocking.booking_calendar_ids_by_integration([row])
    |> Map.fetch!(id)
  end

  defp held_ids(_new), do: []

  defp selected_writable_paths(calendars) do
    for entry <- calendars,
        CalendarEntry.selected_writable?(entry),
        path <- [entry.id, entry.path],
        is_binary(path),
        do: path
  end

  defp entry_in_paths?(entry, paths) do
    Enum.any?(paths, fn path ->
      UriUtils.uri_safe_match?(path, entry.id) or UriUtils.uri_safe_match?(path, entry.path)
    end)
  end

  defp require_held_paths(held, paths, base_url) do
    requested_match? = fn id, path ->
      UriUtils.uri_safe_match?(id, path) or
        UriUtils.uri_safe_match?(collection_path(base_url, id), collection_path(base_url, path))
    end

    if Enum.all?(held, fn id -> Enum.any?(paths, &requested_match?.(id, &1)) end),
      do: :ok,
      else: {:error, :calendar_test_failed}
  end

  defp collection_path(base_url, href) do
    case ProvisioningDiscovery.collection_path(base_url, href) do
      {:ok, path} -> path
      {:error, :invalid_path} -> nil
    end
  end

  defp maybe_rebalance(previous, saved, attrs) do
    if Enum.any?([:is_active, :calendar_list], &Map.has_key?(attrs, &1)) do
      rebalance_primary(previous, saved)
    end
  end

  defp rebalance_primary(previous, saved) do
    user_id = saved.user_id

    cond do
      saved.is_active and !saved.needs_reauth and BookingEligibility.bookable?(saved) ->
        PrimaryElection.adopt_if_vacant(saved)

      PrimaryElection.stored_primary_id(user_id) == previous.id ->
        PrimaryElection.elect_next(user_id, [saved.id])

      true ->
        :ok
    end
  end

  defp write_error(%Changeset{errors: errors}) do
    if Enum.any?(errors, fn {_field, {_message, opts}} -> opts[:constraint] == :unique end),
      do: :calendar_conflict,
      else: :calendar_test_failed
  end

  defp write_error(:not_found), do: :concurrent_change

  defp write_error(code)
       when code in [
              :account_claim_conflict,
              :calendar_conflict,
              :calendar_reauth_required,
              :calendar_test_failed,
              :concurrent_change,
              :dependency_failed,
              :invalid_manifest,
              :outcome_unknown
            ],
       do: code

  defp write_error(_unknown), do: :dependency_failed

  defp after_commit({:ok, {:unchanged, _row, _reconnected?, _resumed?}}), do: {:ok, :unchanged}
  defp after_commit({:error, _error} = error), do: error

  defp after_commit({:ok, {status, row, reconnected?, resumed?}}) do
    Availability.changed(row.user_id)
    if status == :created, do: Telemetry.connected(:calendar, row.provider)

    if reconnected? do
      Connection.reset_host_breaker(row)
      Telemetry.reconnected(:calendar, row.provider)
    end

    if row.is_active and (reconnected? or resumed?) do
      UserRecovery.mark_user_recovered(:calendar, row.id)
    end

    if row.provider == "ics_url" and row.is_active and (status == :created or resumed?) do
      case SyncIcsCalendarWorker.enqueue(row.id) do
        {:ok, _job} -> {:ok, status}
        {:error, _reason} -> {:error, {:committed, :dependency_failed}}
      end
    else
      {:ok, status}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      log_failure("Managed calendar follow-up failed after commit", row.user_id, error)
      {:error, {:committed, :dependency_failed}}
  end

  defp log_failure(message, user_id, error) do
    Logger.warning(message, user_id: user_id, error_type: error.__struct__)
  end
end
