defmodule Tymeslot.Provisioning.EmailBrandSchema do
  @moduledoc "A project's email overrides, storing the inline PNG and its source checksum together."

  use Ecto.Schema

  @type t :: %__MODULE__{
          project_id: String.t(),
          name: String.t() | nil,
          accent_color: String.t() | nil,
          logo_sha256: String.t() | nil,
          logo_bytes: binary() | nil,
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @primary_key {:project_id, :string, autogenerate: false}
  schema "provisioning_email_brands" do
    field(:name, :string)
    field(:accent_color, :string)
    field(:logo_sha256, :string)
    field(:logo_bytes, :binary, redact: true)

    timestamps(type: :utc_datetime_usec)
  end
end
