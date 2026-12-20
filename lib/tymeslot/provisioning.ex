defmodule Tymeslot.Provisioning do
  @moduledoc """
  Internal preflight and account reconciliation for an operator-staged project.
  """

  alias Tymeslot.Provisioning.{
    AccountLifecycle,
    BrandingLifecycle,
    Manifest,
    Preflight,
    PreflightQueries,
    Report,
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

  defp allow_invocation(manifest, :apply, :branding) do
    if PreflightQueries.in_transaction?(),
      do: {:error, Report.manifest_error(manifest.project_id, :apply, :dependency_failed)},
      else: :ok
  end

  defp allow_invocation(_manifest, _mode, _phase), do: :ok

  defp account_result({project, email}, declaration, snapshot, mode, phase, path) do
    {result, user_id} =
      AccountLifecycle.reconcile_with_owner(project, email, declaration, snapshot, mode)

    if phase == :branding and snapshot.brand do
      outcome = BrandingLifecycle.reconcile(project, email, user_id, snapshot.brand, path, mode)
      put_in(result.resources["branding"], outcome)
    else
      result
    end
  end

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
