defmodule Tymeslot.Integrations.Calendar.Reconnection do
  @moduledoc """
  Business logic for reconnecting an existing CalDAV-family calendar
  integration.

  Reconnect is a unified two-phase flow regardless of whether the user is
  rotating a password, swapping accounts, or coming back to add previously
  unselected calendars:

  1. `reconnect/3` runs discovery against the supplied credentials and
     returns `{:ok, :needs_calendar_selection, payload}`. Discovery
     implicitly validates the credentials.
  2. `finalise_account_change/3` persists the new credentials and the
     calendar selection chosen by the user.

  The caller is responsible for pre-ticking the user's existing selections
  (`selected_paths/1`) in the picker UI so a same-account reconnect keeps the
  prior choices unless the user changes them.

  On a same-account CalDAV reconnect, discovery receives the stored calendar
  list so a delegated calendar survives a temporary provider failure
  (`CalDAV.ProxyDiscovery`). Replacing the CalDAV account starts a new
  selection and resets the stored provider state. An Exchange discovery reads the
  login's own mailbox alone, and the stored calendars of the mailboxes the
  integration lists are carried over as they are
  (`Selection.against_listed_mailboxes/2`). Reading them would let one
  mailbox the login can no longer open fail the reconnect, and the list
  cannot be edited until the login works again; the next sync reports such a
  mailbox instead.

  The `_for_user` entry points act for a signed-in user and need a recent
  sign-in (`:session_token`, see `Tymeslot.Auth.RecentAuth`): new
  credentials can point the integration at another account.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Auth
  alias Tymeslot.Integrations.Calendar.Blocking

  alias Tymeslot.Integrations.Calendar.{
    BookingEligibility,
    CalendarEntry,
    CalendarManagedIntegrationQueries,
    CalendarSelectionQueries,
    Creation,
    Defaults,
    ManagedAccount,
    PrimaryElection
  }

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Connection
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.Orchestration.Workflows
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.Shared.PathUtils
  alias Tymeslot.Integrations.HealthCheck.UserRecovery
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Repo
  alias Tymeslot.Security.SsrfGuard
  alias Tymeslot.Utils.UriUtils

  @type integration :: CalendarIntegrationSchema.t()
  @type params :: %{optional(String.t()) => term()}

  @doc "Explains the dashboard refusal to replace a CalDAV account."
  @spec account_change_refusal_message() :: String.t()
  def account_change_refusal_message do
    dgettext(
      "dashboard_calendar_providers",
      "Could not change the CalDAV account. Check for another connection using it. Pause a managed calendar and resolve any linked bookings or pending sync work before trying again."
    )
  end

  @type reconnect_ok ::
          {:ok, :needs_calendar_selection, %{calendars: [map()], credentials: map()}}

  @type reconnect_error ::
          {:error, :invalid_credentials}
          | {:error, {:changeset, Ecto.Changeset.t()}}
          | {:error, term()}

  @doc """
  Reconnect an existing CalDAV-family integration.

  Always runs discovery against the supplied credentials and returns the
  full list of calendars so the caller can prompt the user to confirm or
  adjust their selection. Discovery implicitly validates credentials —
  an auth failure surfaces as `{:error, :invalid_credentials}`.

  Options (keyword):
    * `:discover` — `(provider, url, username, password -> {:ok, %{calendars: …, discovery_credentials: …}} | {:error, term()})`.
      Defaults to `Workflows.discover_and_filter_calendars/6`, closed over this
      integration's owner so the discovery is charged to them. The seam stays
      arity-4 so callers injecting a double need not know about the actor.
  """
  @spec reconnect(integration(), params(), keyword()) :: reconnect_ok() | reconnect_error()
  def reconnect(%CalendarIntegrationSchema{} = integration, params, opts \\ []) do
    default_discover = fn provider, url, username, password ->
      # Past the host breaker: a reconnect is how a server that recovered
      # gets used again, and the breaker its outage opened would refuse it.
      # The connection form asks for credentials alone, so the settings that
      # are not credentials come from the integration.
      Workflows.discover_and_filter_calendars(
        provider,
        url,
        username,
        password,
        integration.user_id,
        skip_breaker: true,
        verify_ssl: integration.verify_ssl,
        known_calendars: known_calendars(integration, url, username)
      )
    end

    discover = Keyword.get(opts, :discover, default_discover)

    with :ok <- check_new_address_port(integration, Map.get(params, "url")),
         :ok <- check_caldav_replacement(integration, params) do
      apply_account_change(integration, params, discover)
    end
  end

  defp known_calendars(%{provider: "caldav"} = integration, url, username) do
    if caldav_replacement?(integration, url, username), do: [], else: integration.calendar_list
  end

  defp known_calendars(integration, _url, _username), do: integration.calendar_list

  defp caldav_replacement?(integration, url, username) do
    case Creation.caldav_account_id(url, username) do
      nil -> false
      account_id -> ManagedAccount.replacement?(integration, account_id)
    end
  end

  defp check_caldav_replacement(%{provider: "caldav"} = integration, params) do
    if caldav_replacement?(integration, params["url"], params["username"]),
      do: CalendarManagedIntegrationQueries.validate_replacement(integration),
      else: :ok
  end

  defp check_caldav_replacement(_integration, _params), do: :ok

  # A new address is held to the port rule before discovery connects to it.
  # The stored one is not, so an integration saved on another port can still
  # be reconnected where it is; the changeset that persists the result makes
  # the same comparison (`Tymeslot.ChangesetValidators.URL.validate_port/3`).
  defp check_new_address_port(%CalendarIntegrationSchema{base_url: stored}, url)
       when is_binary(url) do
    SsrfGuard.validate_port(PathUtils.normalize_base_url(url), saved: stored)
  end

  defp check_new_address_port(_integration, _url), do: :ok

  @doc """
  Starts `reconnect/3` for one of `user_id`'s own integrations, looked up by
  id. An integration that is not theirs is `{:error, :not_found}`, so the id
  can be taken from the browser. Needs a recent sign-in (`:session_token`).
  """
  @spec reconnect_for_user(pos_integer(), pos_integer(), params(), keyword()) ::
          reconnect_ok() | {:error, :not_found | :reauthentication_required} | reconnect_error()
  def reconnect_for_user(user_id, integration_id, params, opts \\ [])
      when is_integer(user_id) and is_integer(integration_id) and is_map(params) do
    with :ok <- Auth.require_recent_authentication(user_id, opts[:session_token]),
         {:ok, integration} <-
           Management.get_calendar_integration(integration_id, user_id) do
      reconnect(integration, params)
    end
  end

  @doc """
  Finishes the account-change branch for one of `user_id`'s own integrations,
  scoped as `reconnect_for_user/4` is and needing a recent sign-in as it
  does. See `finalise_account_change/3`.
  """
  @spec finalise_for_user(
          pos_integer(),
          pos_integer(),
          %{required(:payload) => map(), required(:selected_paths) => [String.t()]},
          keyword()
        ) ::
          {:ok, integration()}
          | {:error, :not_found | :reauthentication_required}
          | {:error, :no_calendars_selected | :calendar_conflict}
          | {:error, {:changeset, Ecto.Changeset.t()}}
  def finalise_for_user(
        user_id,
        integration_id,
        %{payload: payload, selected_paths: paths},
        opts \\ []
      )
      when is_integer(user_id) and is_integer(integration_id) do
    with :ok <- Auth.require_recent_authentication(user_id, opts[:session_token]),
         {:ok, integration} <-
           Management.get_calendar_integration(integration_id, user_id) do
      finalise_account_change(integration, payload, paths)
    end
  end

  @doc """
  Reconnects one of `user_id`'s own CalDAV-family integrations in a single
  step and switches it back on: for a flow with no calendar picker, such as
  setup, where a paused calendar should simply work again.

  Discovery checks the new credentials as `reconnect/3` does. The calendars
  stay as they were chosen; when none of them is found any more, every
  discovered calendar is chosen instead. A paused integration is then
  reactivated, which is refused with `{:error, :duplicate_account}` when
  another active integration already uses the same account. Needs a recent
  sign-in (`:session_token`) and takes the options `reconnect/3` takes.
  """
  @spec reconnect_and_resume_for_user(pos_integer(), pos_integer(), params(), keyword()) ::
          {:ok, integration()}
          | {:error,
             :not_found | :duplicate_account | :no_calendars_selected | :reauthentication_required}
          | reconnect_error()
  def reconnect_and_resume_for_user(user_id, integration_id, params, opts \\ [])
      when is_integer(user_id) and is_integer(integration_id) and is_map(params) do
    with :ok <- Auth.require_recent_authentication(user_id, opts[:session_token]),
         {:ok, integration} <- Management.get_calendar_integration(integration_id, user_id),
         {:ok, :needs_calendar_selection, payload} <- reconnect(integration, params, opts),
         {:ok, updated} <-
           finalise_account_change(integration, payload, kept_paths(integration, payload)) do
      resume(updated)
    end
  end

  @doc """
  The paths of the calendars `integration` syncs now, for a reconnect picker
  to come up with them ticked. Read from the calendar list as well as from
  `calendar_paths`, which only the CalDAV families keep.
  """
  @spec selected_paths(integration()) :: [String.t()]
  def selected_paths(%CalendarIntegrationSchema{} = integration) do
    Enum.uniq(
      Enum.filter(integration.calendar_paths || [], &is_binary/1) ++
        Selection.derive_selected_paths(integration.calendar_list || [])
    )
  end

  defp kept_paths(%CalendarIntegrationSchema{} = integration, %{calendars: calendars}) do
    chosen = selected_paths(integration)
    discovered = Enum.map(calendars, &CalendarEntry.normalize(&1).path)

    case Enum.filter(discovered, fn path ->
           Enum.any?(chosen, &UriUtils.uri_safe_match?(path, &1))
         end) do
      [] -> discovered
      kept -> kept
    end
  end

  defp resume(%CalendarIntegrationSchema{is_active: true} = integration), do: {:ok, integration}

  defp resume(%CalendarIntegrationSchema{} = integration) do
    case Management.reconnect_integration(integration, %{is_active: true}) do
      {:ok, resumed} -> {:ok, resumed}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, {:changeset, changeset}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Persist the new URL, credentials, and calendar selection picked by the
  user. Returns `{:error, :no_calendars_selected}` if the selection is
  empty. A verified same-account reconnect can upgrade a legacy CalDAV ID
  in place. Inconsistent bindings still use the replacement checks.
  """
  @spec finalise_account_change(integration(), map(), [String.t()]) ::
          {:ok, integration()}
          | {:error, :no_calendars_selected | :calendar_conflict | :not_found}
          | {:error, {:changeset, Ecto.Changeset.t()}}
  def finalise_account_change(%CalendarIntegrationSchema{} = integration, payload, selected_paths) do
    valid_paths = Enum.filter(selected_paths, fn p -> is_binary(p) and p != "" end)

    if valid_paths == [] do
      {:error, :no_calendars_selected}
    else
      do_finalise_account_change(integration, payload, valid_paths)
    end
  end

  defp do_finalise_account_change(
         %CalendarIntegrationSchema{} = integration,
         payload,
         selected_paths
       ) do
    %{credentials: creds, calendars: calendars} = payload

    # The selection is the one just made.
    calendar_list =
      Enum.map(calendars, fn cal ->
        entry = CalendarEntry.normalize(cal)
        %{entry | selected: Enum.any?(selected_paths, &UriUtils.uri_safe_match?(entry.path, &1))}
      end)

    credential_attrs = %{
      base_url:
        creds
        |> Map.get(:url)
        |> to_string()
        |> PathUtils.normalize_base_url(),
      username: Map.get(creds, :username),
      password: Map.get(creds, :password)
    }

    # A submitted path that matches no discovered calendar would persist an
    # empty `calendar_paths` behind a successful "reconnected" flash, leaving
    # the integration syncing nothing. Refuse on the derived selection, not on
    # the submitted list, which was already checked by the caller.
    if Selection.derive_selected_paths(calendar_list) == [] do
      {:error, :no_calendars_selected}
    else
      persist_account_change(integration, calendar_list, credential_attrs)
    end
  end

  defp persist_account_change(integration, calendar_list, credential_attrs) do
    case save_reconnection(integration, calendar_list, credential_attrs) do
      {:ok, updated} ->
        Connection.reset_host_breaker(updated)
        Telemetry.reconnected(:calendar, updated.provider)
        {:ok, updated}

      {:error, %Ecto.Changeset{} = cs} ->
        {:error, {:changeset, cs}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp save_reconnection(%{provider: "caldav"} = integration, calendar_list, attrs) do
    case Creation.caldav_account_id(attrs.base_url, attrs.username) do
      nil ->
        {:error, :calendar_conflict}

      account_id ->
        save_caldav(integration, calendar_list, Map.put(attrs, :provider_account_id, account_id))
    end
  end

  defp save_reconnection(integration, calendar_list, attrs) do
    Blocking.replace_selection(integration, fn stored ->
      {Selection.carry_blocking_choices(calendar_list, stored.calendar_list), attrs}
    end)
  end

  defp save_caldav(integration, calendar_list, attrs) do
    PrimaryElection.under_lock(
      integration.user_id,
      fn ->
        with {:ok, stored} <- CalendarSelectionQueries.lock_stored(integration.id),
             {:ok, saved} <- reconcile_caldav(stored, calendar_list, attrs) do
          saved
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end,
      cache_of: [integration.id]
    )
  end

  defp reconcile_caldav(stored, calendar_list, attrs) do
    rows = CalendarManagedIntegrationQueries.list_for_user(stored.user_id)

    if ManagedAccount.conflict?(rows, attrs.provider_account_id, stored.id) do
      {:error, :calendar_conflict}
    else
      case ManagedAccount.reconnect_kind(stored, attrs.provider_account_id) do
        :replacement -> replace_caldav_account(stored, calendar_list, attrs)
        kind -> keep_caldav_account(stored, calendar_list, attrs, kind)
      end
    end
  end

  defp keep_caldav_account(stored, calendar_list, attrs, kind) do
    # Keep equivalent native spellings. A historical ID can be upgraded with
    # the verified credentials, unless the real login would overflow the column.
    credentials =
      if kind == :backfilled_account and
           length(String.to_charlist(attrs.provider_account_id)) <= 255,
         do: attrs,
         else: Map.delete(attrs, :provider_account_id)

    list = Selection.carry_blocking_choices(calendar_list, stored.calendar_list)
    Blocking.replace_selection(stored, list, credentials)
  end

  defp replace_caldav_account(stored, calendar_list, attrs) do
    prepared = Map.merge(attrs, Selection.calendar_list_attrs(calendar_list))

    with :ok <- CalendarManagedIntegrationQueries.validate_replacement(stored),
         :ok <- CalendarManagedIntegrationQueries.clear_events(stored.id, true),
         {:ok, saved} <- CalendarManagedIntegrationQueries.update(stored, prepared, true, true),
         {:ok, saved} <- Defaults.ensure_default_booking_calendar(saved) do
      rebalance_primary(saved)
      UserRecovery.mark_user_recovered(:calendar, saved.id)
      {:ok, saved}
    end
  end

  defp rebalance_primary(%{is_active: false}), do: :ok

  defp rebalance_primary(saved) do
    cond do
      BookingEligibility.bookable?(saved) ->
        PrimaryElection.adopt_if_vacant(saved)

      PrimaryElection.stored_primary_id(saved.user_id) == saved.id ->
        PrimaryElection.elect_next(saved.user_id, [saved.id])

      true ->
        :ok
    end
  end

  defp apply_account_change(%CalendarIntegrationSchema{} = integration, params, discover) do
    case discover.(
           integration.provider,
           Map.get(params, "url"),
           Map.get(params, "username"),
           Map.get(params, "password")
         ) do
      {:ok, %{calendars: calendars, discovery_credentials: credentials}} ->
        {:ok, :needs_calendar_selection,
         %{
           calendars: Selection.against_listed_mailboxes(integration, calendars),
           credentials: credentials
         }}

      # Discovery hands back `{category, message}`, with the category derived
      # from the raw provider error before the message was localised. Branch
      # on the category only: `message` is display text and, once translated,
      # carries no English keywords left to match on.
      {:error, {:auth, _message}} ->
        {:error, :invalid_credentials}

      {:error, {_category, message}} when is_binary(message) ->
        {:error, message}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
