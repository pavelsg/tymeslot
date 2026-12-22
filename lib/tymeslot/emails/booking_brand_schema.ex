defmodule Tymeslot.Emails.BookingBrandSchema do
  @moduledoc "An organizer's explicit overrides for booking email branding."

  use Ecto.Schema
  use Gettext, backend: TymeslotWeb.Gettext

  import Ecto.Changeset

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Utils.Colour

  @max_name_length 60
  @max_logo_bytes 1_048_576

  @type t :: %__MODULE__{
          user_id: pos_integer() | nil,
          name: String.t() | nil,
          accent_color: String.t() | nil,
          logo_bytes: binary() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @primary_key false
  schema "booking_email_brands" do
    belongs_to(:user, UserSchema, primary_key: true)
    field(:name, :string)
    field(:accent_color, :string)
    field(:logo_bytes, :binary, redact: true)
    timestamps(type: :utc_datetime_usec)
  end

  @doc "Builds changes from submitted text and an already normalized inline PNG."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(brand, attrs) do
    brand
    |> cast(attrs, [:name, :accent_color, :logo_bytes])
    |> normalize_name()
    |> normalize_accent()
    |> validate_change(:logo_bytes, &valid_logo/2)
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:logo_bytes, name: :booking_email_brands_logo_size)
  end

  @doc "Maximum incoming or stored logo size in bytes."
  @spec logo_max_bytes() :: pos_integer()
  def logo_max_bytes, do: @max_logo_bytes

  defp normalize_name(changeset) do
    case fetch_change(changeset, :name) do
      {:ok, name} when is_binary(name) ->
        if String.valid?(name) and not Regex.match?(~r/\p{Cc}/u, name) do
          changeset
          |> put_change(:name, String.trim(name))
          |> validate_length(:name, max: @max_name_length, count: :codepoints)
        else
          add_error(changeset, :name, dgettext_noop("errors", "is invalid"))
        end

      _unchanged_or_inherited ->
        changeset
    end
  end

  defp normalize_accent(changeset) do
    case fetch_change(changeset, :accent_color) do
      {:ok, value} when is_binary(value) ->
        case Colour.cast_hex(value) do
          {:ok, normalized} ->
            put_change(changeset, :accent_color, normalized)

          :error ->
            add_error(
              changeset,
              :accent_color,
              dgettext_noop("errors", "must be a hex colour such as #14b8a6")
            )
        end

      _unchanged_or_inherited ->
        changeset
    end
  end

  # The storage boundary normalizes and decodes the upload. The changeset also
  # enforces the format and size promised to the inline attachment renderer.
  defp valid_logo(:logo_bytes, <<137, "PNG", 13, 10, 26, 10, _rest::binary>> = bytes)
       when byte_size(bytes) <= @max_logo_bytes,
       do: []

  defp valid_logo(:logo_bytes, _other), do: [logo_bytes: dgettext_noop("errors", "is invalid")]
end
