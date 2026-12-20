defmodule Tymeslot.Provisioning.Branding do
  @moduledoc """
  Resolves and validates project branding against the account's own booking page.
  """

  alias Ecto.Changeset
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.ThemeCustomizations
  alias Tymeslot.ThemeCustomizations.Options.Palette
  alias Tymeslot.ThemeCustomizations.{Specs, Storage, ThemeCustomizationSchema}
  alias Tymeslot.Themes.Catalog

  @palette_keys ~w(color_scheme custom_palette_seed)

  @doc """
  Returns the supplied settings for the effective theme, and the inherited
  or overridden logo. A switch to a different theme discards project settings
  specific to the former theme. An account palette choice replaces the
  project palette as a whole.
  """
  @spec effective(map() | nil, map() | nil, ProfileSchema.t() | nil) :: map() | nil
  def effective(nil, nil, _profile), do: nil

  def effective(project, account, profile) do
    project = project || %{}
    account = account || %{}
    project_theme = Map.get(project, "theme", %{})
    account_theme = Map.get(account, "theme", %{})
    name = Map.get(account_theme, "name", project_theme["name"])

    inherited =
      if theme_id(name, profile) == theme_id(project_theme["name"], profile),
        do: Map.get(project_theme, "settings", %{}),
        else: %{}

    overrides = Map.get(account_theme, "settings", %{})

    inherited =
      if Map.take(overrides, @palette_keys) == %{},
        do: inherited,
        else: Map.drop(inherited, @palette_keys)

    %{
      name: name,
      settings: Map.merge(inherited, overrides),
      logo: Map.get(account, "logo", project["logo"])
    }
  end

  @doc """
  Validates a named project theme against its native defaults before reading
  account state. An unnamed theme's settings are validated per profile while
  preparing its plan. Conflicting palette choices are invalid for any theme.
  """
  @spec valid_project_theme?(map() | nil) :: boolean()
  def valid_project_theme?(%{"theme" => %{"name" => name} = theme}) do
    settings = Map.get(theme, "settings", %{})

    with {:ok, id} <- theme_id(name, nil),
         {:ok, spec} <- Catalog.customization_spec(id),
         {:ok, _changes} <- changed_settings(spec, nil, settings) do
      true
    else
      _invalid -> false
    end
  end

  def valid_project_theme?(%{"theme" => %{"settings" => settings}}),
    do: not conflicting_palette?(settings)

  def valid_project_theme?(_branding), do: true

  @doc """
  Builds a branding plan from the effective settings and target customization.
  If the project did not name a theme, validate its original settings against
  the profile's existing theme and customization before validating the merged
  settings. A missing profile uses the native default.
  """
  @spec prepare(map(), ProfileSchema.t() | nil, map() | nil) ::
          {:ok, map()} | {:error, :unsupported_theme_option | :invalid_project_settings}
  def prepare(brand, profile, project \\ nil) do
    with {:ok, theme_id} <- theme_id(brand.name, profile),
         {:ok, spec} <- Catalog.customization_spec(theme_id),
         row = customization(profile, theme_id),
         :ok <- validate_unnamed_project(project, profile, theme_id, row),
         :ok <- validate_logo_slot(brand.logo, spec),
         {:ok, settings} <- changed_settings(spec, row, brand.settings) do
      {:ok,
       %{
         profile_id: profile && profile.id,
         selected_theme: current_theme(profile),
         theme_id: theme_id,
         spec: spec,
         customization: row,
         settings: settings,
         logo: brand.logo
       }}
    else
      {:error, :invalid_project_settings} = error -> error
      _invalid -> {:error, :unsupported_theme_option}
    end
  end

  defp validate_unnamed_project(%{"theme" => %{"settings" => settings} = theme}, profile, id, row)
       when not is_map_key(theme, "name") and map_size(settings) > 0 do
    project_theme = current_theme(profile)

    with {:ok, spec} <- Catalog.customization_spec(project_theme),
         stored = if(project_theme == id, do: row, else: customization(profile, project_theme)),
         {:ok, _settings} <- changed_settings(spec, stored, settings) do
      :ok
    else
      _invalid -> {:error, :invalid_project_settings}
    end
  end

  defp validate_unnamed_project(_project, _profile, _id, _row), do: :ok

  defp customization(nil, _theme_id), do: nil

  defp customization(profile, theme_id),
    do: ThemeCustomizations.get_by_profile_and_theme(profile.id, theme_id)

  @doc "Predicts the profile-scope branding change using live asset presence."
  @spec prediction(map()) :: :unchanged | :would_create | :would_update
  def prediction(plan) do
    cond do
      not changed?(plan) -> :unchanged
      plan.customization == nil and customization_changed?(plan) -> :would_create
      plan.profile_id == nil -> :would_create
      true -> :would_update
    end
  end

  @doc "Whether any declared setting or the managed logo requires a customization write."
  @spec customization_changed?(map()) :: boolean()
  def customization_changed?(plan), do: plan.settings != %{} or logo_changed?(plan)

  @doc "Whether the staged digest needs installation on this profile's target theme."
  @spec logo_changed?(map()) :: boolean()
  def logo_changed?(%{logo: nil}), do: false

  def logo_changed?(%{customization: %ThemeCustomizationSchema{} = row} = plan) do
    path = row.installed_logo_path

    row.logo_source_sha256 != String.downcase(plan.logo["sha256"]) or
      path != row.settings["logo_path"] or
      not Storage.image_present?(plan.profile_id, plan.theme_id, path)
  end

  def logo_changed?(_plan), do: true

  defp changed?(plan),
    do: plan.selected_theme != plan.theme_id or customization_changed?(plan)

  @doc "Returns the profile theme selector, falling back to the native default."
  @spec current_theme(ProfileSchema.t() | nil) :: String.t()
  def current_theme(%ProfileSchema{booking_theme: id}) when is_binary(id), do: id
  def current_theme(_profile), do: Catalog.default_id()

  defp theme_id(nil, profile), do: {:ok, current_theme(profile)}

  defp theme_id(name, _profile) do
    case Enum.find(Catalog.valid_keys(), &(Atom.to_string(&1) == name)) do
      nil -> :error
      key -> Catalog.key_to_id(key)
    end
  end

  defp validate_logo_slot(nil, _spec), do: :ok

  defp validate_logo_slot(_logo, spec) do
    with {:ok, _group, :image} <- Specs.upload_group(spec, :logo_path), do: :ok
  end

  defp changed_settings(_spec, _row, settings) when map_size(settings) == 0, do: {:ok, %{}}

  defp changed_settings(spec, row, settings) do
    types = Specs.setting_types(spec)
    keys = MapSet.new(Map.keys(types), &Atom.to_string/1)

    with true <- Enum.all?(Map.keys(settings), &MapSet.member?(keys, &1)),
         false <- conflicting_palette?(settings),
         {:ok, options} <- palette_options(spec, settings) do
      changeset = ThemeCustomizationSchema.settings_changeset(spec, row && row.settings, options)
      settings_delta(changeset, options)
    else
      _invalid -> :error
    end
  end

  defp conflicting_palette?(settings), do: map_size(Map.take(settings, @palette_keys)) == 2

  defp palette_options(spec, %{"color_scheme" => scheme} = settings) do
    # Validate the explicit name even when it matches a stale stored name that
    # was ignored because the custom seed controlled the palette.
    with %{schemes: schemes} = group <- Specs.group(spec, Palette),
         true <- scheme in schemes,
         {:ok, changes} <- Palette.changes("scheme", scheme, group) do
      {:ok, Map.merge(settings, changes)}
    else
      _invalid -> :error
    end
  end

  defp palette_options(_spec, settings), do: {:ok, settings}

  # Apply with the exact submitted options so native cross-field validation
  # and normalization are identical to the comparison performed here.
  defp settings_delta(%Changeset{valid?: true, changes: changes}, settings) do
    if map_size(changes) == 0, do: {:ok, %{}}, else: {:ok, settings}
  end

  defp settings_delta(_changeset, _settings), do: :error
end
