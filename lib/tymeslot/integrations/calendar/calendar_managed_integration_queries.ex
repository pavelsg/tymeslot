defmodule Tymeslot.Integrations.Calendar.CalendarManagedIntegrationQueries do
  @moduledoc "Reads account bindings and persists provisioning changes without logging credentials."

  import Ecto.Query

  alias Ecto.Changeset
  alias Oban.Job
  alias Oban.Worker
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Repo
  alias Tymeslot.Workers.SyncCalDavCalendarWorker
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  @account_ids_migration 20_260_323_000_001

  @doc "Reads an owner's rows for a provider, including paused integrations."
  @spec list_for_user(pos_integer(), String.t()) :: [CalendarIntegrationSchema.t()]
  def list_for_user(user_id, provider \\ "caldav") do
    Repo.all(
      from(row in CalendarIntegrationSchema,
        where: row.user_id == ^user_id and row.provider == ^provider
      ),
      log: false
    )
  end

  @doc """
  Checks whether the row existed before this database introduced native
  account IDs. Only such rows can safely interpret a matching row-ID suffix
  as a backfill marker rather than as a previous numeric login.
  """
  @spec predates_account_ids?(CalendarIntegrationSchema.t()) :: boolean()
  def predates_account_ids?(%CalendarIntegrationSchema{inserted_at: %DateTime{} = created}) do
    source = Repo.config()[:migration_source] || "schema_migrations"

    Repo.exists?(
      from(migration in source,
        where:
          migration.version == ^@account_ids_migration and
            migration.inserted_at > type(^DateTime.to_naive(created), :naive_datetime)
      ),
      log: false
    )
  end

  def predates_account_ids?(%CalendarIntegrationSchema{}), do: false

  @doc "Inserts the first integration for the scoped operator key."
  @spec insert(map(), String.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Changeset.t()}
  def insert(attrs, key) do
    attrs
    |> CalendarIntegrationSchema.provisioned_changeset(key)
    |> Repo.insert(log: false)
  end

  @doc "Updates a locked calendar, resetting provider state when the tested account changed."
  @spec update(CalendarIntegrationSchema.t(), map(), boolean(), boolean()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Changeset.t()}
  def update(row, attrs, reconnected?, account_changed?) do
    row
    |> CalendarIntegrationSchema.changeset(attrs)
    |> reset_connection(reconnected?)
    |> reset_provider_sync(account_changed?)
    |> Repo.update(log: false)
  end

  @doc "Refuses replacement while a managed account is active or the integration is in use."
  @spec validate_replacement(CalendarIntegrationSchema.t()) :: :ok | {:error, :calendar_conflict}
  def validate_replacement(%CalendarIntegrationSchema{} = row) do
    if (is_binary(row.managed_key) and row.is_active) or in_use?(row.id) or
         (row.provider == "ics_url" and syncing?(row.id, SyncIcsCalendarWorker)),
       do: {:error, :calendar_conflict},
       else: :ok
  end

  @doc "Checks for native activity that must stay with this calendar account."
  @spec in_use?(pos_integer()) :: boolean()
  def in_use?(integration_id) do
    referenced?(MeetingSchema, integration_id) or referenced?(MeetingTypeSchema, integration_id) or
      pending_writes?(integration_id) or syncing?(integration_id, SyncCalDavCalendarWorker)
  end

  defp referenced?(schema, id),
    do: Repo.exists?(from(row in schema, where: row.calendar_integration_id == ^id))

  defp pending_writes?(id) do
    Repo.exists?(
      from(row in ProviderCalendarEventSchema,
        where: row.calendar_integration_id == ^id and row.sync_state != "synced"
      )
    )
  end

  defp syncing?(id, module) do
    worker = Worker.to_string(module)

    Repo.exists?(
      from(job in Job,
        where:
          job.state == "executing" and job.worker == ^worker and
            fragment("?->>'calendar_integration_id' = ?", job.args, ^Integer.to_string(id))
      )
    )
  end

  @doc "Removes the previous account's cached events under the caller's cache and row locks."
  @spec clear_events(pos_integer(), boolean()) :: :ok
  def clear_events(_id, false), do: :ok

  def clear_events(id, true) do
    # Keep the existing identity reservation even when no events were cached.
    # This DELETE deliberately does not trigger native event-deletion handling.
    Repo.delete_all(
      from(row in ProviderCalendarEventSchema, where: row.calendar_integration_id == ^id)
    )

    # Event choices are keyed by integration and UID. The new account can
    # publish the same UID without inheriting choices made on the old one.
    Repo.delete_all(
      from(row in BookabilityOverrideSchema, where: row.calendar_integration_id == ^id)
    )

    Repo.delete_all(from(row in ColourOverride, where: row.calendar_integration_id == ^id))

    :ok
  end

  @doc "Takes the native cache lock for an account replacement, before locking its owner."
  @spec lock_cache(CalendarIntegrationSchema.t() | nil, boolean()) :: :ok
  def lock_cache(%CalendarIntegrationSchema{id: id}, true),
    do: IntegrationCacheQueries.lock_cache_class(id)

  def lock_cache(_row, _account_unchanged), do: :ok

  defp reset_connection(changeset, true) do
    Changeset.change(changeset, needs_reauth: false, sync_error: nil)
  end

  defp reset_connection(changeset, false), do: changeset

  # A sync token from another account cannot describe collections on the
  # new account, even when it happens to use the same path strings.
  defp reset_provider_sync(changeset, true) do
    changeset
    |> Changeset.change(
      caldav_sync_tokens: %{},
      caldav_sync_tier: nil,
      default_booking_calendar_id: nil,
      last_external_sync_at: nil,
      last_full_sync_at: nil
    )
    |> Changeset.put_embed(:removed_calendars, [])
  end

  defp reset_provider_sync(changeset, false), do: changeset
end
