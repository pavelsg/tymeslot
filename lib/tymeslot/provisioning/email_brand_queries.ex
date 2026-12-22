defmodule Tymeslot.Provisioning.EmailBrandQueries do
  @moduledoc "Reads and writes persisted provisioning project email brands."

  import Ecto.Query

  alias Tymeslot.Provisioning.{ClaimSchema, EmailBrandSchema}
  alias Tymeslot.Repo

  @doc "Reads the brand through the organizer's native user ID and project claim."
  @spec for_organizer(pos_integer()) :: Tymeslot.Provisioning.EmailBranding.brand() | nil
  def for_organizer(user_id) do
    Repo.one(
      from claim in ClaimSchema,
        join: brand in EmailBrandSchema,
        on: claim.project_id == brand.project_id,
        where: claim.user_id == ^user_id,
        select: map(brand, [:name, :accent_color, :logo_bytes])
    )
  end

  @doc "Reads the editable values and source checksum without loading the inline logo."
  @spec metadata(String.t(), keyword()) :: map() | nil
  def metadata(project, opts \\ []) do
    query =
      select(project_query(project), [brand], map(brand, [:name, :accent_color, :logo_sha256]))

    Repo.one(if opts[:lock], do: lock(query, "FOR UPDATE"), else: query)
  end

  @doc "Inserts the first brand unless another transaction has already created it."
  @spec insert(String.t(), keyword()) :: boolean()
  def insert(project, fields) do
    row = [project_id: project, inserted_at: fields[:updated_at]] ++ fields

    {count, _rows} =
      Repo.insert_all(EmailBrandSchema, [row],
        on_conflict: :nothing,
        conflict_target: [:project_id]
      )

    count == 1
  end

  @doc "Updates the previously locked project brand with the supplied field changes."
  @spec update(String.t(), keyword()) :: :ok
  def update(project, fields) do
    {1, _rows} = Repo.update_all(project_query(project), set: fields)
    :ok
  end

  defp project_query(project),
    do: from(brand in EmailBrandSchema, where: brand.project_id == ^project)
end
