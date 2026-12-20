defmodule Tymeslot.Provisioning do
  @moduledoc """
  Internal preflight and account reconciliation for an operator-staged project.
  """

  alias Tymeslot.Provisioning.{
    AccountLifecycle,
    BrandingLifecycle,
    CalendarLifecycle,
    Manifest,
    Preflight,
    PreflightQueries,
    Report,
    SmtpLifecycle,
    StagedFiles
  }

  @doc """
  Reads and validates every declared resource before any external operation.

  Both modes perform the same checks. With a valid mode, refusals carry a
  sanitized report. An invalid option list cannot identify a reporting mode.
  """
  @spec preflight_file(term(), term()) ::
          {:ok, Manifest.t()} | {:error, Report.t() | :invalid_options}
  def preflight_file(path, check: check) when is_boolean(check) do
    with {:ok, manifest, mode} <- read_manifest(path, check) do
      Preflight.validate(manifest, path, mode)
    end
  end

  def preflight_file(_path, _options), do: {:error, :invalid_options}

  @doc """
  Reconciles account and profile fields after a read-only preflight of the
  entire declaration. Returns identity outcomes for this phase. A preflight
  refusal returns a report before any account transaction begins.
  The `{:ok, report}` tuple means reconciliation ran. Use its `ok` field
  to tell whether every account succeeded.
  """
  @spec reconcile_identity_file(term(), term()) ::
          {:ok, Report.t()} | {:error, Report.t() | :invalid_options}
  def reconcile_identity_file(path, check: check) when is_boolean(check) do
    reconcile_file(path, check, :identity)
  end

  def reconcile_identity_file(_path, _options), do: {:error, :invalid_options}

  @doc "Reconciles identity and profile-scoped branding after shared project preflight."
  @spec reconcile_branding_file(term(), term()) ::
          {:ok, Report.t()} | {:error, Report.t() | :invalid_options}
  def reconcile_branding_file(path, check: check) when is_boolean(check) do
    reconcile_file(path, check, :branding)
  end

  def reconcile_branding_file(_path, _options), do: {:error, :invalid_options}

  @doc "Reconciles identity, booking branding and per-user SMTP after project preflight."
  @spec reconcile_smtp_file(term(), term()) ::
          {:ok, Report.t()} | {:error, Report.t() | :invalid_options}
  def reconcile_smtp_file(path, check: check) when is_boolean(check) do
    reconcile_file(path, check, :smtp)
  end

  def reconcile_smtp_file(_path, _options), do: {:error, :invalid_options}

  @doc "Reconciles the project including each owner's managed CalDAV integrations."
  @spec reconcile_calendars_file(term(), term()) ::
          {:ok, Report.t()} | {:error, Report.t() | :invalid_options}
  def reconcile_calendars_file(path, check: check) when is_boolean(check) do
    reconcile_file(path, check, :calendars)
  end

  def reconcile_calendars_file(_path, _options), do: {:error, :invalid_options}

  defp reconcile_file(path, check, phase) do
    with {:ok, manifest, mode} <- read_manifest(path, check),
         :ok <- allow_invocation(manifest, mode, phase),
         {:ok, snapshots} <- Preflight.prepare(manifest, path, mode) do
      results =
        Map.new(manifest.accounts, fn {email, declaration} ->
          snapshot = Map.fetch!(snapshots, email)
          key = {manifest.project_id, email}
          {email, account_result(key, declaration, snapshot, mode, phase, path)}
        end)

      {:ok, Report.build(manifest.project_id, mode, results)}
    end
  end

  defp allow_invocation(manifest, :apply, phase) when phase in [:branding, :smtp, :calendars] do
    if PreflightQueries.in_transaction?(),
      do: {:error, Report.manifest_error(manifest.project_id, :apply, :dependency_failed)},
      else: :ok
  end

  defp allow_invocation(_manifest, _mode, _phase), do: :ok

  defp account_result({project, email}, declaration, snapshot, mode, phase, path) do
    {result, user_id} =
      AccountLifecycle.reconcile_with_owner(project, email, declaration, snapshot, mode)

    result
    |> reconcile_branding({project, email, user_id}, snapshot.brand, mode, phase, path)
    |> reconcile_smtp({project, email, user_id}, snapshot.smtp, mode, phase)
    |> reconcile_calendars({project, email, user_id}, snapshot.calendars, mode, phase)
  end

  defp reconcile_branding(result, {project, email, user_id}, plan, mode, phase, path)
       when is_map(plan) and phase in [:branding, :smtp, :calendars] do
    outcome = BrandingLifecycle.reconcile(project, email, user_id, plan, path, mode)
    put_in(result.resources["branding"], outcome)
  end

  defp reconcile_branding(result, _owner, _plan, _mode, _phase, _path), do: result

  defp reconcile_smtp(result, {project, email, user_id}, plan, mode, phase)
       when is_map(plan) and phase in [:smtp, :calendars] do
    outcome = SmtpLifecycle.reconcile(project, email, user_id, plan, mode)
    put_in(result.resources["smtp"], outcome)
  end

  defp reconcile_smtp(result, _owner, _plan, _mode, _phase), do: result

  defp reconcile_calendars(result, owner, plans, mode, :calendars) do
    Enum.reduce(Enum.sort_by(plans, &elem(&1, 0)), result, fn {key, plan}, acc ->
      outcome = CalendarLifecycle.reconcile(owner, key, plan, mode)
      put_in(acc.resources["calendars." <> key], outcome)
    end)
  end

  defp reconcile_calendars(result, _owner, _plans, _mode, _phase), do: result

  defp read_manifest(path, check) do
    mode = if check, do: :check, else: :apply

    with {:ok, bytes} <- StagedFiles.read_manifest(path),
         {:ok, manifest} <- Manifest.decode(bytes) do
      {:ok, manifest, mode}
    else
      {:error, :invalid_manifest} ->
        {:error, Report.manifest_error(nil, mode, :invalid_manifest)}

      {:error, project_id, code} ->
        {:error, Report.manifest_error(project_id, mode, code)}
    end
  end
end
