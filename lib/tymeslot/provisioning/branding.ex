defmodule Tymeslot.Provisioning.Branding do
  @moduledoc """
  Resolves and validates project branding against the account's own booking page.
  """

  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.ThemeCustomizations
  alias Tymeslot.ThemeCustomizations.{Specs, ThemeCustomizationSchema}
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
  Checks option support and values against a saved profile or native defaults.
  No customization or upload is created.
  """
  @spec validate(map(), ProfileSchema.t() | nil) :: :ok | {:error, :unsupported_theme_option}
  def validate(brand, profile) do
    with {:ok, theme_id} <- theme_id(brand.name, profile),
         {:ok, spec} <- Catalog.customization_spec(theme_id),
         true <-
           is_nil(brand.logo) or
             match?({:ok, _group, :image}, Specs.upload_group(spec, :logo_path)),
         true <- valid_settings?(brand.settings, profile, theme_id, spec) do
      :ok
    else
      _invalid -> {:error, :unsupported_theme_option}
    end
  end

  defp theme_id(nil, %ProfileSchema{booking_theme: id}) when is_binary(id), do: {:ok, id}
  defp theme_id(nil, _profile), do: {:ok, Catalog.default_id()}

  defp theme_id(name, _profile) do
    case Enum.find(Catalog.valid_keys(), &(Atom.to_string(&1) == name)) do
      nil -> :error
      key -> Catalog.key_to_id(key)
    end
  end

  defp valid_settings?(settings, _profile, _id, _spec) when map_size(settings) == 0, do: true

  defp valid_settings?(settings, profile, id, spec) do
    types = Specs.setting_types(spec)
    keys = MapSet.new(Map.keys(types), &Atom.to_string/1)

    if Enum.all?(Map.keys(settings), &MapSet.member?(keys, &1)) do
      customization = profile && ThemeCustomizations.get_by_profile_and_theme(profile.id, id)

      ThemeCustomizationSchema.settings_changeset(
        spec,
        customization && customization.settings,
        settings
      ).valid?
    else
      false
    end
  end
end
