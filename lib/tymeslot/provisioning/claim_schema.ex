defmodule Tymeslot.Provisioning.ClaimSchema do
  @moduledoc """
  Durable binding from an operator-declared address to a project and user.

  Deleting the user leaves the claim with a nil user ID so the old address
  cannot be reused by an unattended provisioning run.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.ChangesetValidators.Email
  alias Tymeslot.Provisioning.Manifest

  @max_user_id 9_223_372_036_854_775_807

  @type t :: %__MODULE__{
          id: pos_integer() | nil,
          project_id: String.t() | nil,
          email: String.t() | nil,
          user_id: pos_integer() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "provisioning_account_claims" do
    field(:project_id, :string)
    field(:email, :string, redact: true)
    belongs_to(:user, UserSchema)
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Validates an initial binding to an existing native user."
  @spec create_changeset(String.t(), String.t(), pos_integer()) :: Ecto.Changeset.t()
  def create_changeset(project_id, email, user_id) do
    %__MODULE__{}
    |> cast(%{project_id: project_id, email: email, user_id: user_id}, [
      :project_id,
      :email,
      :user_id
    ])
    |> validate_required([:project_id, :email, :user_id])
    |> validate_project_id()
    |> normalize_email()
    |> validate_length(:email, max: 255, count: :codepoints)
    |> Email.validate_email(:email)
    |> validate_number(:user_id, greater_than: 0, less_than_or_equal_to: @max_user_id)
    |> unique_constraint(:email)
    |> unique_constraint(:user_id)
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:project_id, name: :provisioning_account_claims_project_id_format)
    |> check_constraint(:email, name: :provisioning_account_claims_email_normalized)
  end

  defp validate_project_id(changeset) do
    validate_change(changeset, :project_id, fn :project_id, value ->
      if Manifest.valid_project_id?(value), do: [], else: [project_id: "is invalid"]
    end)
  end

  defp normalize_email(changeset) do
    case fetch_change(changeset, :email) do
      {:ok, email} ->
        if String.valid?(email) do
          put_change(changeset, :email, email |> String.trim() |> String.downcase())
        else
          changeset |> delete_change(:email) |> add_error(:email, "is invalid")
        end

      :error ->
        changeset
    end
  end
end
