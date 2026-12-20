defmodule Tymeslot.ThemeCustomizations.ThemeCustomizationSchema do
  @moduledoc """
  Schema for user theme customizations including color schemes and backgrounds.

  The options a theme offers live in `settings`, a string-keyed map whose keys
  are the ones the theme's customisation spec declares
  (`Tymeslot.ThemeCustomizations.Specs.setting_types/1`).
  `video_processing_status` is a column of its own, outside the spec and
  outside this changeset: the processing state of each uploaded video, keyed
  by its asset field (`%{"background_video_path" => "completed"}`), written in
  place by `ThemeCustomizationQueries.update_video_processing_status/3`.
  The profile's provisioned logo may carry the digest of the original upload
  and the immutable stored reference installed for that digest.
  """

  use Ecto.Schema
  use Gettext, backend: TymeslotWeb.Gettext

  import Ecto.Changeset

  alias Ecto.Changeset
  alias Tymeslot.BookingPages.BookingPageSchema
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.ThemeCustomizations.Spec
  alias Tymeslot.ThemeCustomizations.Specs
  alias Tymeslot.ThemeCustomizations.Storage
  alias Tymeslot.Themes.Catalog

  @type t :: %__MODULE__{
          id: integer() | nil,
          profile_id: integer() | nil,
          booking_page_id: integer() | nil,
          theme_id: String.t() | nil,
          settings: Spec.settings() | nil,
          video_processing_status: %{optional(String.t()) => String.t()},
          logo_source_sha256: String.t() | nil,
          installed_logo_path: String.t() | nil,
          profile: ProfileSchema.t() | Ecto.Association.NotLoaded.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "theme_customizations" do
    field(:theme_id, :string)
    field(:settings, :map, default: %{})
    field(:video_processing_status, :map, default: %{})
    field(:logo_source_sha256, :string)
    field(:installed_logo_path, :string)

    belongs_to(:profile, ProfileSchema, foreign_key: :profile_id)
    # Set for a booking page's own colours; NULL for the profile's own page.
    belongs_to(:booking_page, BookingPageSchema)

    timestamps(type: :utc_datetime)
  end

  @doc """
  Casts the shared columns and hands the theme's own settings to its
  customisation spec, which validates them (including whether the theme
  supports the option at all). `attrs` carries the settings flat, beside the
  columns (`%{"theme_id" => _, "background_type" => _}`).
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(theme_customization, attrs) do
    theme_customization
    |> cast(attrs, [:profile_id, :theme_id, :booking_page_id])
    |> validate_required([:profile_id, :theme_id])
    |> apply_theme_spec(attrs)
    |> clear_unmanaged_logo_provenance()
    |> foreign_key_constraint(:profile_id)
    |> foreign_key_constraint(:booking_page_id)
    |> unique_constraint([:profile_id, :theme_id])
    |> unique_constraint([:booking_page_id, :theme_id])
  end

  @doc """
  Records the verified source digest and new logo with the theme settings.
  The caller supplies the path returned by native scoped asset storage.
  """
  @spec provisioned_logo_changeset(t(), map(), %{sha256: String.t(), path: String.t()}) ::
          Changeset.t()
  def provisioned_logo_changeset(%__MODULE__{} = customization, attrs, %{
        sha256: digest,
        path: path
      })
      when is_map(attrs) do
    with true <- valid_digest?(digest),
         true <- Storage.image_path_in_scope?(attrs["profile_id"], attrs["theme_id"], path),
         {:ok, spec} <- Catalog.customization_spec(attrs["theme_id"]),
         {:ok, group, :image} <- Specs.upload_group(spec, :logo_path) do
      logo_attrs = Map.merge(attrs, Specs.upload_changes(group, :logo_path, path))
      put_logo_provenance(changeset(customization, logo_attrs), digest, path)
    else
      _invalid -> invalid_logo_source(customization)
    end
  end

  def provisioned_logo_changeset(%__MODULE__{} = customization, _attrs, _source),
    do: invalid_logo_source(customization)

  defp invalid_logo_source(customization) do
    customization
    |> change()
    |> add_error(:logo_source_sha256, "has invalid logo provenance")
  end

  defp valid_digest?(digest) do
    is_binary(digest) and byte_size(digest) == 64 and
      Regex.match?(~r/\A[0-9a-f]{64}\z/, digest)
  end

  defp put_logo_provenance(changeset, digest, path) do
    if is_nil(get_field(changeset, :booking_page_id)) and logo_path(changeset) == path do
      changeset
      |> put_change(:logo_source_sha256, digest)
      |> put_change(:installed_logo_path, path)
    else
      add_error(changeset, :installed_logo_path, "must match the profile logo")
    end
  end

  # A dashboard save carries the same row forward. Its ordinary settings
  # changes can retain the provenance only while the installed logo lives on
  # that profile's own page.
  defp clear_unmanaged_logo_provenance(changeset) do
    if is_nil(get_field(changeset, :booking_page_id)) and
         not changed?(changeset, :profile_id) and not changed?(changeset, :theme_id) and
         logo_path(changeset) == get_field(changeset, :installed_logo_path) do
      changeset
    else
      changeset
      |> put_change(:logo_source_sha256, nil)
      |> put_change(:installed_logo_path, nil)
    end
  end

  defp logo_path(changeset), do: (get_field(changeset, :settings) || %{})["logo_path"]

  defp apply_theme_spec(changeset, attrs) do
    case get_field(changeset, :theme_id) do
      nil ->
        changeset

      theme_id ->
        case Catalog.customization_spec(theme_id) do
          {:ok, spec} ->
            put_settings(changeset, spec, attrs)

          {:error, :theme_not_found} ->
            add_error(changeset, :theme_id, dgettext_noop("errors", "must be a valid theme"))
        end
    end
  end

  # The spec validates a schemaless changeset over its own settings, starting
  # from the stored ones as `Specs.settings/2` reads them: the theme's
  # defaults for what is not stored (a row not yet inserted, or a group the
  # spec gained since), and a group's defaults in place of settings it no
  # longer accepts. So only what `attrs` changes is judged, and a stale value
  # in one group cannot block a save of another. Its errors land on the
  # parent under the setting's name, and the result replaces `settings`
  # whole, holding only the keys the spec declares and leaving out the empty
  # ones.
  defp put_settings(changeset, spec, attrs) do
    settings = settings_changeset(spec, get_field(changeset, :settings), attrs)

    changeset =
      Enum.reduce(settings.errors, changeset, fn {key, {message, opts}}, acc ->
        add_error(acc, key, message, opts)
      end)

    put_change(
      changeset,
      :settings,
      for(
        {key, value} <- apply_changes(settings),
        value != nil,
        into: %{},
        do: {Atom.to_string(key), value}
      )
    )
  end

  @doc """
  Validates settings against a theme's stored choices or its native defaults.
  This form also works before the profile has an ID.
  """
  @spec settings_changeset(module(), map() | nil, map()) :: Changeset.t()
  def settings_changeset(spec, current_settings, attrs) do
    types = Specs.setting_types(spec)
    current = Specs.settings(spec, current_settings || %{})
    stored = Map.new(types, fn {key, _type} -> {key, Map.get(current, Atom.to_string(key))} end)
    spec.changeset(Changeset.change({stored, types}), attrs)
  end
end
