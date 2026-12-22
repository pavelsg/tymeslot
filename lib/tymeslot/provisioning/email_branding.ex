defmodule Tymeslot.Provisioning.EmailBranding do
  @moduledoc """
  Reconciles project-scoped booking email branding. The inline logo lives
  in the same row as its checksum so one commit installs both.
  """

  require Logger

  alias Tymeslot.Media.ImageMetadata

  alias Tymeslot.Provisioning.{
    EmailBrandQueries,
    Identity,
    PreflightQueries,
    Report,
    StagedFiles
  }

  alias Tymeslot.Repo
  alias Tymeslot.Utils.Colour

  @max_logo_side 400
  @max_logo_bytes 1_048_576
  @max_name_length 60

  @type brand :: %{
          name: String.t() | nil,
          accent_color: String.t() | nil,
          logo_bytes: binary() | nil
        }
  @type plan :: %{before: map() | nil, desired: map(), logo_bytes: binary() | nil}
  @type owner :: {String.t(), pos_integer()}

  @doc "Reads the brand through the organizer's native user ID and project claim."
  @spec for_organizer(pos_integer() | nil) :: brand() | nil
  def for_organizer(user_id) when is_integer(user_id) and user_id > 0,
    do: EmailBrandQueries.for_organizer(user_id)

  def for_organizer(_user_id), do: nil

  @doc "Validates an email brand declaration and captures its preflight baseline."
  @spec prepare(String.t(), map() | nil, Path.t()) ::
          {:ok, plan() | nil} | {:error, :invalid_manifest | :invalid_logo}
  def prepare(_project, nil, _path), do: {:ok, nil}
  def prepare(_project, attrs, _path) when map_size(attrs) == 0, do: {:ok, nil}

  def prepare(project, attrs, path) do
    before = EmailBrandQueries.metadata(project)

    with {:ok, desired} <- text_attributes(attrs),
         {:ok, logo} <- prepare_logo(attrs["logo"], before, path) do
      desired = if logo, do: Map.put(desired, :logo_sha256, logo.sha256), else: desired
      {:ok, %{before: before, desired: desired, logo_bytes: logo && logo.bytes}}
    end
  end

  @doc "Predicts or writes the shared brand after an account has bound to the project."
  @spec reconcile(String.t(), owner() | nil, plan(), Report.mode()) :: Report.outcome()
  def reconcile(_project, _owner, plan, :check) do
    cond do
      matches?(plan.before, plan.desired) -> :unchanged
      is_nil(plan.before) -> :would_create
      true -> :would_update
    end
  end

  def reconcile(_project, nil, _plan, :apply), do: :blocked

  def reconcile(project, owner, plan, :apply) do
    case Repo.transaction(fn -> reconcile_locked(project, owner, plan) end) do
      {:ok, status} -> status
      {:error, :rollback} -> {:failed, :dependency_failed}
      {:error, code} -> {:failed, code}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Project email branding commit could not be confirmed",
        error_type: error.__struct__
      )

      {:failed, :outcome_unknown}
  end

  defp reconcile_locked(project, {email, user_id}, plan) do
    case Identity.verify_bound_owner(project, email, user_id, PreflightQueries.lock_user(email)) do
      :ok -> write_brand(project, EmailBrandQueries.metadata(project, lock: true), plan)
      {:error, reason} -> Repo.rollback(reason)
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Project email branding write rolled back", error_type: error.__struct__)
      Repo.rollback(:dependency_failed)
  end

  defp write_brand(project, current, plan) do
    cond do
      matches?(current, plan.desired) ->
        :unchanged

      conflicting?(plan, current) ->
        Repo.rollback(:concurrent_change)

      is_nil(current) ->
        insert_brand(project, plan)

      true ->
        :ok = EmailBrandQueries.update(project, write_fields(plan, current))
        :updated
    end
  end

  defp insert_brand(project, plan) do
    if EmailBrandQueries.insert(project, write_fields(plan, nil)) do
      :created
    else
      # Another owner can install this project while we hold a different
      # user lock. Compare the winner against the original preflight read.
      write_brand(project, EmailBrandQueries.metadata(project, lock: true), plan)
    end
  end

  defp matches?(current, desired),
    do: Enum.all?(desired, fn {key, value} -> current && current[key] == value end)

  defp conflicting?(plan, current) do
    Enum.any?(plan.desired, fn {key, value} ->
      previous = value_at(plan.before, key)
      latest = value_at(current, key)
      latest != previous and latest != value
    end)
  end

  defp value_at(nil, _key), do: nil
  defp value_at(row, key), do: Map.fetch!(row, key)

  defp write_fields(plan, current) do
    changed = Map.reject(plan.desired, fn {key, value} -> value_at(current, key) == value end)

    changed =
      if Map.has_key?(changed, :logo_sha256),
        do: Map.put(changed, :logo_bytes, plan.logo_bytes),
        else: changed

    [updated_at: DateTime.utc_now()] ++ Map.to_list(changed)
  end

  defp text_attributes(attrs) do
    with {:ok, name} <- normalize_name(attrs["name"]),
         {:ok, accent} <- normalize_accent(attrs["accent_color"]) do
      {:ok,
       Map.reject(%{name: name, accent_color: accent}, fn {_key, value} -> is_nil(value) end)}
    end
  end

  defp normalize_name(nil), do: {:ok, nil}

  defp normalize_name(value) do
    name = String.trim(value)

    if length(String.to_charlist(name)) in 1..@max_name_length and
         not Regex.match?(~r/\p{Cc}/u, value),
       do: {:ok, name},
       else: {:error, :invalid_manifest}
  end

  defp normalize_accent(nil), do: {:ok, nil}

  defp normalize_accent(value) do
    case Colour.cast_hex(value) do
      {:ok, hex} -> {:ok, hex}
      :error -> {:error, :invalid_manifest}
    end
  end

  defp prepare_logo(nil, _before, _path), do: {:ok, nil}

  defp prepare_logo(declaration, before, path) do
    with {:ok, staged} <- StagedFiles.read_logo(path, declaration),
         {:ok, bytes} <- inline_logo(staged, value_at(before, :logo_sha256)) do
      {:ok, %{sha256: staged.sha256, bytes: bytes}}
    end
  end

  defp inline_logo(%{sha256: digest}, digest), do: {:ok, nil}

  defp inline_logo(staged, _previous_digest) do
    case ImageMetadata.png_thumbnail(staged.bytes, @max_logo_side) do
      {:ok, bytes} when byte_size(bytes) in 1..@max_logo_bytes -> {:ok, bytes}
      _invalid -> {:error, :invalid_logo}
    end
  end
end
