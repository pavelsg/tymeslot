defmodule Tymeslot.Provisioning.ClaimQueries do
  @moduledoc "Reads and inserts project bindings without modifying native user records."

  import Ecto.Query

  alias Tymeslot.Provisioning.ClaimSchema
  alias Tymeslot.Repo

  @doc """
  Reads all claims matching a normalized address or a native user ID.

  Apply passes `lock: true` in a transaction after acquiring any required
  user row lock. Checking both directions catches stale addresses and a user
  already bound under another address.
  """
  @spec lookup([String.t()], [pos_integer()], keyword()) :: [ClaimSchema.t()]
  def lookup(emails, user_ids, opts \\ []) do
    query =
      from(claim in ClaimSchema,
        where: claim.email in ^emails or claim.user_id in ^user_ids,
        order_by: claim.id
      )

    query = if Keyword.get(opts, :lock, false), do: lock(query, "FOR UPDATE"), else: query
    Repo.all(query, log: false)
  end

  @doc "Inserts the first binding for an account."
  @spec insert(String.t(), String.t(), pos_integer()) ::
          {:ok, ClaimSchema.t()} | {:error, Ecto.Changeset.t()}
  def insert(project_id, email, user_id) do
    project_id
    |> ClaimSchema.create_changeset(email, user_id)
    |> Repo.insert(log: false)
  end
end
