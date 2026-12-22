defmodule Tymeslot.Emails.BookingBrandQueries do
  @moduledoc "Persists booking email settings under the organizer's native user ID."

  alias Tymeslot.Emails.BookingBrandSchema
  alias Tymeslot.Repo

  @doc "Returns an organizer's stored overrides."
  @spec get(pos_integer()) :: BookingBrandSchema.t() | nil
  def get(user_id), do: Repo.get(BookingBrandSchema, user_id)

  @doc "Writes edits to the locked owner's brand, skipping an unchanged row."
  @spec save(Ecto.Changeset.t()) :: {:ok, BookingBrandSchema.t()} | {:error, Ecto.Changeset.t()}
  def save(%Ecto.Changeset{valid?: false} = changeset), do: {:error, changeset}

  def save(%Ecto.Changeset{changes: changes, data: brand}) when map_size(changes) == 0,
    do: {:ok, brand}

  def save(changeset), do: Repo.insert_or_update(changeset)
end
