defmodule Tymeslot.Provisioning.Branding do
  @moduledoc """
  Resolves and validates project branding against the account's own booking page.
  """

  alias Ecto.Changeset
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.ThemeCustomizations
  alias Tymeslot.ThemeCustomizations.{Specs, Storage, ThemeCustomizationSchema}
  alias Tymeslot.Themes.Catalog

  @doc """
  Returns the supplied settings for the effective theme, and the inherited
  or overridden logo. A switch to a different theme discards project settings
  specific to the former theme.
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

    %{
      name: name,
      settings: Map.merge(inherited, Map.get(account_theme, "settings", %{})),
      logo: Map.get(account, "logo", project["logo"])
    }
  end

  @doc "Checks a declared public theme name even when every account overrides it."
  @spec valid_project_theme?(map() | nil) :: boolean()
  def valid_project_theme?(%{"theme" => %{"name" => name}}),
    do: match?({:ok, _id}, theme_id(name, nil))

  def valid_project_theme?(_branding), do: true

  @doc """
  Validates the effective settings and captures the target row and theme
  selector used to predict changes. A missing profile uses the native default.
  """
  @spec prepare(map(), ProfileSchema.t() | nil) ::
          {:ok, map()} | {:error, :unsupported_theme_option}
  def prepare(brand, profile) do
    with {:ok, theme_id} <- theme_id(brand.name, profile),
         {:ok, spec} <- Catalog.customization_spec(theme_id),
         :ok <- validate_logo_slot(brand.logo, spec),
         customization =
           profile && ThemeCustomizations.get_by_profile_and_theme(profile.id, theme_id),
         {:ok, settings} <- changed_settings(spec, customization, brand.settings) do
      {:ok,
       %{
         profile_id: profile && profile.id,
         selected_theme: current_theme(profile),
         theme_id: theme_id,
         spec: spec,
         customization: customization,
         settings: settings,
         logo: brand.logo
       }}
    else
      _invalid -> {:error, :unsupported_theme_option}
    end
  end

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

    if Enum.all?(Map.keys(settings), &MapSet.member?(keys, &1)) do
      changeset = ThemeCustomizationSchema.settings_changeset(spec, row && row.settings, settings)
      settings_delta(changeset, settings)
    else
      :error
    end
  end

  # Apply with the exact submitted options so native cross-field validation
  # and normalization are identical to the comparison performed here.
  defp settings_delta(%Changeset{valid?: true, changes: changes}, settings) do
    if map_size(changes) == 0, do: {:ok, %{}}, else: {:ok, settings}
  end

  defp settings_delta(_changeset, _settings), do: :error
end
