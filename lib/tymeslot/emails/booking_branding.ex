defmodule Tymeslot.Emails.BookingBranding do
  @moduledoc """
  Manages the organizer's booking email overrides independently of delivery.
  Uploaded images are normalized to small inline PNGs before any write.
  """

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Emails.{BookingBrandQueries, BookingBrandSchema}
  alias Tymeslot.Media.ImageMetadata
  alias Tymeslot.Repo

  @brand_fields [:name, :accent_color, :logo_bytes]
  @logo_extensions ~w(.png .jpg .jpeg .webp)
  @max_logo_side 400

  @typep error :: Changeset.t() | :not_found | :invalid_logo | :busy | :concurrent_change
  @typep option :: {:expected, BookingBrandSchema.t() | nil}

  @doc "Returns the organizer's saved overrides, if any."
  @spec get(pos_integer() | nil) :: BookingBrandSchema.t() | nil
  def get(user_id) when is_integer(user_id) and user_id > 0, do: BookingBrandQueries.get(user_id)
  def get(_user_id), do: nil

  @doc "Validates a draft against the stored brand for editing or preview."
  @spec changeset(BookingBrandSchema.t() | nil, map()) :: Changeset.t()
  def changeset(brand, attrs),
    do: BookingBrandSchema.changeset(brand || %BookingBrandSchema{}, attrs)

  @doc "Accepted extensions for a booking email logo upload."
  @spec logo_extensions() :: [String.t()]
  def logo_extensions, do: @logo_extensions

  @doc "Maximum upload size in bytes."
  @spec logo_max_bytes() :: pos_integer()
  defdelegate logo_max_bytes(), to: BookingBrandSchema

  @doc "Decodes a supported image and returns a bounded PNG for inline use."
  @spec prepare_logo(term()) :: {:ok, binary()} | {:error, :invalid_logo | :busy}
  def prepare_logo(bytes) when is_binary(bytes) do
    max_bytes = logo_max_bytes()

    with true <- byte_size(bytes) in 1..max_bytes,
         {:ok, png} <- ImageMetadata.png_thumbnail(bytes, @logo_extensions, @max_logo_side),
         true <- byte_size(png) in 1..max_bytes do
      {:ok, png}
    else
      {:error, :busy} = error -> error
      _invalid -> {:error, :invalid_logo}
    end
  end

  def prepare_logo(_other), do: {:error, :invalid_logo}

  @doc """
  Sets the supplied overrides for the acting organizer. A nil value restores
  inheritance. A supplied `:expected` snapshot rejects conflicting changes
  to submitted fields, while preserving changes to all omitted fields.
  """
  @spec update(pos_integer(), map(), [option()]) ::
          {:ok, BookingBrandSchema.t()} | {:error, error()}
  def update(user_id, attrs, opts \\ []) when is_integer(user_id) and is_map(attrs) do
    attrs = Map.take(attrs, @brand_fields)

    with {:ok, attrs} <- normalize_logo(attrs) do
      Repo.transaction(fn ->
        with {:ok, _owner} <- UserQueries.get_user_for_update(user_id),
             {:ok, brand} <- save(user_id, attrs, Keyword.fetch(opts, :expected)) do
          brand
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  defp normalize_logo(%{logo_bytes: nil} = attrs), do: {:ok, attrs}

  defp normalize_logo(%{logo_bytes: bytes} = attrs) do
    with {:ok, png} <- prepare_logo(bytes), do: {:ok, %{attrs | logo_bytes: png}}
  end

  defp normalize_logo(attrs), do: {:ok, attrs}

  defp save(user_id, attrs, expected) do
    current = BookingBrandQueries.get(user_id) || %BookingBrandSchema{user_id: user_id}
    draft = BookingBrandSchema.changeset(current, attrs)

    if draft.valid? and conflicting?(draft, expected),
      do: {:error, :concurrent_change},
      else: BookingBrandQueries.save(draft)
  end

  defp conflicting?(_draft, :error), do: false

  defp conflicting?(draft, {:ok, expected}) do
    previous = expected || %BookingBrandSchema{}

    Enum.any?(draft.changes, fn {field, _value} ->
      Map.fetch!(draft.data, field) != Map.fetch!(previous, field)
    end)
  end
end
