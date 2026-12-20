defmodule Tymeslot.EmailSending.IdentityLifecycle do
  @moduledoc """
  Shared SMTP test and write mechanics for dashboard and release callers.

  Callers establish the owner and authorize each operation before entering
  this boundary. Reads and writes here use the same guarded revisions, testing
  budget, connection reservation, bound encryption, and owner change notices.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Ecto.Changeset
  alias Swoosh.Email
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.EmailSending

  alias Tymeslot.EmailSending.{
    Connections,
    SendingIdentityQueries,
    SendingIdentitySchema,
    Settings
  }

  alias Tymeslot.Features
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter

  # Edits the owner is not emailed about: the display name cannot redirect
  # mail or credentials anywhere. Every other field notifies, including any
  # added to the schema later, so a new field cannot change silently.
  @silent_fields [:from_name]

  @doc "Distinguishes an instance or plan refusal from a feature-checker failure."
  @spec access(pos_integer()) :: :ok | :refused | {:error, :feature_access_checker_failed}
  def access(user_id) do
    with true <- EmailSending.deployment_enabled?(),
         :ok <- Features.check_access(user_id, :custom_sender) do
      :ok
    else
      false -> :refused
      {:error, :feature_access_checker_failed} = error -> error
      {:error, _refusal} -> :refused
    end
  end

  @doc "Deletes the matching owner revision and queues the owner notice atomically."
  @spec delete_version(pos_integer(), :new | Settings.version()) :: :ok | {:error, term()}
  def delete_version(user_id, {id, revision}) do
    with_change_notice(user_id, "deleted", fn ->
      SendingIdentityQueries.delete(user_id, id, revision)
    end)
  end

  def delete_version(_user_id, :new), do: {:error, :not_found}

  defp charge_test(user_id) do
    case RateLimiter.consume(:custom_sender_test, user_id, 1) do
      :ok -> :ok
      {:error, {:rate_limited, _remaining}} -> {:error, :rate_limited}
    end
  end

  @doc "Reads the matching owner revision or initializes the still-absent identity."
  @spec load_revision(pos_integer(), :new | Settings.version()) ::
          {:ok, SendingIdentitySchema.t()} | {:error, :stale}
  def load_revision(user_id, expected_version) do
    case {SendingIdentityQueries.get_for_user(user_id), expected_version} do
      {nil, :new} ->
        {:ok, %SendingIdentitySchema{user_id: user_id}}

      {%SendingIdentitySchema{id: id, revision: revision} = settings, {id, revision}} ->
        {:ok, settings}

      _missing_or_changed ->
        {:error, :stale}
    end
  end

  @doc """
  Resolves credentials before charging the test budget and reserving a connection.
  The caller passes the freshly loaded verified owner, the only test recipient.
  """
  @spec test_candidate(UserSchema.t(), SendingIdentitySchema.t(), (Email.t(), map() -> result)) ::
          result | {:error, atom()}
        when result: term()
  def test_candidate(
        %UserSchema{id: user_id} = user,
        %SendingIdentitySchema{} = candidate,
        deliver
      ) do
    with {:ok, transport} <- transport_credentials(candidate),
         :ok <- charge_test(user_id) do
      Connections.with_owner(user_id, fn ->
        deliver.(test_email(user, candidate), transport)
      end)
    end
  end

  @doc "Resolves the credentials to pass to SMTP transport only."
  @spec transport_credentials(SendingIdentitySchema.t()) ::
          {:ok, map()} | {:error, :credentials_unavailable}
  def transport_credentials(candidate) do
    with {:ok, username} <- credential(candidate, :username),
         {:ok, password} <- credential(candidate, :password) do
      {:ok,
       %{
         host: candidate.host,
         port: candidate.port,
         security: candidate.security,
         username: username,
         password: password
       }}
    end
  end

  # A submitted credential wins. A blank one falls back to the stored value,
  # which the changeset has already cleared when the server changed.
  defp credential(candidate, field) do
    case Map.fetch!(candidate, field) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _blank -> stored_credential(candidate, field)
    end
  end

  defp stored_credential(candidate, field) do
    case SendingIdentitySchema.decrypt_credential(candidate, field) do
      {:ok, plaintext} when is_binary(plaintext) and plaintext != "" -> {:ok, plaintext}
      _unavailable -> {:error, :credentials_unavailable}
    end
  end

  defp test_email(user, candidate) do
    Email.new()
    |> Email.from({candidate.from_name, candidate.from_address})
    |> Email.to(user.email)
    |> Email.subject(dgettext("emails_account", "SMTP sending test"))
    |> Email.text_body(dgettext("emails_account", "Your SMTP server accepted this test message."))
  end

  defp persist_tested(settings, changeset) do
    revision = if is_nil(settings.id), do: 1, else: settings.revision + 1

    changeset =
      changeset
      |> SendingIdentitySchema.encrypt_credentials()
      |> Changeset.change(
        tested_revision: revision,
        tested_at: Clock.utc_now()
      )
      # A booking send can report failure while this network test is running.
      # Force both clears even when they were nil in the pre-test snapshot.
      |> Changeset.force_change(:last_error, nil)
      |> Changeset.force_change(:last_failed_at, nil)
      |> Changeset.force_change(:failing_notice_owed, false)

    if is_nil(settings.id),
      do: SendingIdentityQueries.insert(changeset),
      else: SendingIdentityQueries.update(changeset)
  end

  @doc """
  Saves the candidate whose test was accepted with the same activation state.
  A disabled sender remains disabled, so its notice waits briefly for activation.
  """
  @spec save_tested(pos_integer(), SendingIdentitySchema.t(), Changeset.t()) ::
          {:ok, SendingIdentitySchema.t()} | {:error, term()}
  def save_tested(user_id, settings, changeset) do
    with_change_notice(
      user_id,
      saved_change(settings, changeset),
      fn -> persist_tested(settings, changeset) end,
      awaiting_activation: not settings.enabled
    )
  end

  @doc "Requires test evidence for the current identity revision."
  @spec tested(SendingIdentitySchema.t()) :: :ok | {:error, :not_tested}
  def tested(%SendingIdentitySchema{
        revision: revision,
        tested_revision: revision,
        tested_at: %DateTime{}
      }),
      do: :ok

  def tested(_settings), do: {:error, :not_tested}

  @doc "Persists the requested activation and queues the owner notice atomically."
  @spec set_enabled(SendingIdentitySchema.t(), boolean()) ::
          {:ok, SendingIdentitySchema.t()} | {:error, term()}
  def set_enabled(settings, enabled) do
    with_change_notice(settings.user_id, lifecycle_change(settings, enabled), fn ->
      settings |> Changeset.change(enabled: enabled) |> update_lifecycle()
    end)
  end

  @doc "Returns the owner notice action for an activation change."
  @spec lifecycle_change(SendingIdentitySchema.t(), boolean()) :: String.t() | nil
  def lifecycle_change(%SendingIdentitySchema{enabled: enabled}, enabled), do: nil
  def lifecycle_change(_settings, true), do: "enabled"
  def lifecycle_change(_settings, false), do: "disabled"

  @doc "Returns the owner notice action for a tested save unless only the name changed."
  @spec saved_change(SendingIdentitySchema.t(), Changeset.t()) :: String.t() | nil
  def saved_change(%SendingIdentitySchema{id: nil}, _changeset), do: "added"

  def saved_change(_settings, changeset) do
    notified = SendingIdentitySchema.fields() -- @silent_fields
    if Enum.any?(notified, &Changeset.changed?(changeset, &1)), do: "updated"
  end

  # Runs `write` and schedules the owner's change notice in one transaction,
  # so a change never commits without its email. `nil` is no notice. `opts`
  # go to the scheduler. Returns what `write` returned: `{:ok, result}`, a
  # bare `:ok`, or its error.
  defp with_change_notice(user_id, change, write, opts \\ [])

  defp with_change_notice(_user_id, nil, write, _opts), do: write.()

  defp with_change_notice(user_id, change, write, opts) do
    transaction =
      Repo.transaction(fn ->
        with {:ok, written} <- written(write.()),
             :ok <- EmailScheduler.schedule_custom_sender_changed(user_id, change, opts) do
          written
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    if transaction == {:ok, :ok}, do: :ok, else: transaction
  end

  defp written(:ok), do: {:ok, :ok}
  defp written(result), do: result

  # Activation changes invalidate older forms but do not change the tested
  # SMTP payload. Carry its test evidence to the new lifecycle revision.
  defp update_lifecycle(changeset) do
    if changeset.data.tested_revision == changeset.data.revision do
      changeset
      |> Changeset.change(tested_revision: changeset.data.revision + 1)
      |> SendingIdentityQueries.update()
    else
      SendingIdentityQueries.update(changeset)
    end
  end
end
