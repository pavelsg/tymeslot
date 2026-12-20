defmodule Tymeslot.Provisioning.BrandingLifecycle do
  @moduledoc """
  Installs project branding on the reconciled owner's profile booking page.
  Native uploads get unique paths. The selector, settings and provenance
  commit together, with file cleanup decided only after the transaction.
  """

  require Logger

  alias Tymeslot.Profiles

  alias Tymeslot.Provisioning.{
    Branding,
    ClaimQueries,
    Identity,
    PreflightQueries,
    Report,
    StagedFiles
  }

  alias Tymeslot.Repo
  alias Tymeslot.ThemeCustomizations.{Assets, FileLifecycle, ThemeCustomizationQueries}

  @doc "Predicts or applies the branding prepared during preflight."
  @spec reconcile(String.t(), String.t(), pos_integer() | nil, map(), Path.t(), Report.mode()) ::
          Report.outcome()
  def reconcile(_project, _email, _user_id, plan, _path, :check), do: Branding.prediction(plan)
  def reconcile(_project, _email, nil, _plan, _path, :apply), do: :blocked

  def reconcile(project, email, user_id, plan, path, :apply) do
    with :ok <- require_top_level(),
         %{} = profile <- Profiles.get_profile(user_id),
         :ok <- profile_matches(plan, profile),
         {:ok, upload} <- prepare_upload(plan, profile.id, path) do
      scope = %{profile_id: profile.id, theme_id: plan.theme_id}

      outcome = run_transaction(project, email, user_id, plan, scope, upload)
      settle(outcome, plan, scope, upload)
    else
      nil -> {:failed, :concurrent_change}
      {:error, code} -> {:failed, code}
    end
  end

  defp require_top_level do
    if PreflightQueries.in_transaction?(), do: {:error, :dependency_failed}, else: :ok
  end

  defp prepare_upload(plan, profile_id, path) do
    if Branding.logo_changed?(plan) do
      with {:ok, logo} <- StagedFiles.read_logo(path, plan.logo),
           {:ok, stored_path} <- Assets.prepare_logo(profile_id, plan.theme_id, logo.bytes) do
        {:ok, %{sha256: logo.sha256, path: stored_path}}
      else
        {:error, :asset_write_failed} -> {:error, :dependency_failed}
        {:error, code} -> {:error, code}
      end
    else
      {:ok, nil}
    end
  end

  defp run_transaction(project, email, user_id, plan, scope, upload) do
    Repo.transaction(fn -> write_brand(project, email, user_id, plan, scope, upload) end)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Provisioned branding transaction outcome is unknown",
        profile_id: scope.profile_id,
        error_type: error.__struct__
      )

      {:error, :outcome_unknown}
  end

  defp write_brand(project, email, user_id, plan, scope, upload) do
    with :ok <- verify_owner(project, email, user_id),
         {:ok, profile, row} <- lock_brand(user_id, plan, scope),
         {:ok, saved} <- persist_customization(row, plan, scope, upload),
         :ok <- select_theme(profile, plan) do
      {status(plan, row, saved), row, saved}
    else
      {:error, code} -> Repo.rollback(code)
    end
  rescue
    # An exception inside the callback cannot commit. Exceptions outside
    # this block may come from COMMIT after the server has selected a file.
    error in [DBConnection.ConnectionError, Ecto.ConstraintError, Postgrex.Error] ->
      Logger.warning("Provisioned branding write rolled back",
        profile_id: scope.profile_id,
        error_type: error.__struct__
      )

      Repo.rollback(:dependency_failed)
  end

  defp verify_owner(project, email, user_id) do
    case PreflightQueries.lock_user(email) do
      %{id: ^user_id, deletion_scheduled_at: nil} = user ->
        claims = ClaimQueries.lookup([email], [user_id], lock: true)
        verify_claim(project, email, user, claims)

      _changed ->
        {:error, :concurrent_change}
    end
  end

  defp verify_claim(project, email, user, [_binding] = claims),
    do: Identity.ownership(project, email, user, claims)

  defp verify_claim(_project, _email, _user, _claims), do: {:error, :account_claim_conflict}

  defp lock_brand(user_id, plan, scope) do
    with %{id: id} = profile when id == scope.profile_id <- PreflightQueries.lock_profile(user_id),
         :ok <- profile_matches(plan, profile),
         row = ThemeCustomizationQueries.lock_by_profile_and_theme(id, scope.theme_id),
         true <- same_row?(row, plan.customization) do
      {:ok, profile, row}
    else
      _changed -> {:error, :concurrent_change}
    end
  end

  defp profile_matches(plan, profile) do
    if plan.profile_id in [nil, profile.id] and
         plan.selected_theme == Branding.current_theme(profile),
       do: :ok,
       else: {:error, :concurrent_change}
  end

  defp same_row?(left, right) do
    fields = [:id, :settings, :installed_logo_path, :logo_source_sha256]
    snapshot(left, fields) == snapshot(right, fields)
  end

  defp snapshot(nil, _fields), do: nil
  defp snapshot(row, fields), do: Map.take(row, fields)

  defp persist_customization(row, plan, scope, nil) do
    if Branding.logo_changed?(%{plan | customization: row, profile_id: scope.profile_id}) do
      # A previously present file disappeared after the candidate decision.
      {:error, :concurrent_change}
    else
      write_settings(row, plan.settings, scope)
    end
  end

  defp persist_customization(row, plan, scope, upload) do
    result =
      ThemeCustomizationQueries.write_provisioned_logo(
        row,
        scope.profile_id,
        scope.theme_id,
        plan.settings,
        upload
      )

    normalize_write(result)
  end

  defp write_settings(row, settings, _scope) when map_size(settings) == 0, do: {:ok, row}

  defp write_settings(nil, settings, scope) do
    settings
    |> Map.merge(%{"profile_id" => scope.profile_id, "theme_id" => scope.theme_id})
    |> ThemeCustomizationQueries.create()
    |> normalize_write()
  end

  defp write_settings(row, settings, _scope) do
    row |> ThemeCustomizationQueries.update(settings) |> normalize_write()
  end

  defp normalize_write({:ok, :exists}), do: {:error, :concurrent_change}
  defp normalize_write({:ok, row}), do: {:ok, row}
  defp normalize_write({:error, :concurrent_change} = error), do: error
  defp normalize_write({:error, _reason}), do: {:error, :dependency_failed}

  defp select_theme(_profile, %{selected_theme: theme, theme_id: theme}), do: :ok

  defp select_theme(profile, %{theme_id: theme_id}) do
    case Profiles.update_booking_theme(profile, theme_id) do
      {:ok, _updated} -> :ok
      {:error, _reason} -> {:error, :dependency_failed}
    end
  end

  defp status(_plan, nil, %{id: _id}), do: :created

  defp status(plan, previous, saved) do
    cond do
      plan.profile_id == nil and plan.selected_theme != plan.theme_id -> :created
      plan.selected_theme != plan.theme_id or previous != saved -> :updated
      true -> :unchanged
    end
  end

  @doc "Finalizes files only after the outcome of the top-level transaction is known."
  @spec settle(term(), map(), map(), %{sha256: String.t(), path: String.t()} | nil) ::
          Report.outcome()
  def settle({:ok, {status, previous, saved}}, plan, _scope, _upload) do
    cleanup_replaced(plan.spec, previous, saved)
    status
  end

  def settle({:error, :outcome_unknown}, plan, scope, upload) do
    # Keep both files unless a fresh read proves our unique asset was selected.
    # An intervening save can replace it before this read, so absence alone
    # cannot prove what committed.
    case reread_install(scope, upload) do
      {:ok, saved} ->
        cleanup_confirmed_logo(plan, saved)
        status(plan, plan.customization, saved)

      :unknown ->
        {:failed, :outcome_unknown}
    end
  end

  def settle({:error, code}, _plan, scope, upload) do
    if upload, do: FileLifecycle.discard_upload(upload.path, scope)
    {:failed, if(code == :rollback, do: :dependency_failed, else: code)}
  end

  defp cleanup_replaced(_spec, nil, _saved), do: :ok
  defp cleanup_replaced(_spec, previous, previous), do: :ok

  defp cleanup_replaced(spec, previous, saved),
    do: FileLifecycle.cleanup_replaced_files(spec, previous, saved)

  defp cleanup_confirmed_logo(%{customization: nil}, _saved), do: :ok

  defp cleanup_confirmed_logo(plan, saved) do
    # A second write may have changed unrelated assets before our reread.
    # Only the previous logo belongs to this transaction's cleanup.
    previous_logo = plan.customization.settings["logo_path"]
    previous = %{saved | settings: Map.put(saved.settings, "logo_path", previous_logo)}
    cleanup_replaced(plan.spec, previous, saved)
  end

  defp reread_install(_scope, nil), do: :unknown

  defp reread_install(scope, upload) do
    case ThemeCustomizationQueries.get_by_profile_and_theme(scope.profile_id, scope.theme_id) do
      %{installed_logo_path: path, logo_source_sha256: digest, settings: %{"logo_path" => path}} =
          saved
      when path == upload.path and digest == upload.sha256 ->
        {:ok, saved}

      _unproven ->
        :unknown
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Could not verify the installed logo after a commit error",
        profile_id: scope.profile_id,
        error_type: error.__struct__
      )

      :unknown
  end
end
