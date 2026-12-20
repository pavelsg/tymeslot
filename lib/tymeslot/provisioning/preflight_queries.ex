defmodule Tymeslot.Provisioning.PreflightQueries do
  @moduledoc """
  Reads the account and profile state needed to validate a project declaration.
  """
  import Ecto.Query

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Repo

  @user_fields [:id, :email, :name, :locale, :verified_at, :deletion_scheduled_at]
  @profile_fields [
    :id,
    :username,
    :full_name,
    :timezone,
    :booking_theme,
    :allowed_embed_domains,
    :content_locale,
    :translation_locales,
    :offer_all_locales,
    :booking_page_published_at
  ]

  @doc "Whether the caller already owns a transaction and must defer file cleanup."
  @spec in_transaction?() :: boolean()
  def in_transaction?, do: Repo.in_transaction?()

  @doc """
  Looks up all declared addresses using the native case-insensitive unique
  index, including legacy mixed-case rows. Auth credentials stay in the DB.
  """
  @spec users_by_email([String.t()]) :: %{String.t() => UserSchema.t()}
  def users_by_email(emails) do
    from(u in UserSchema,
      left_join: p in assoc(u, :profile),
      where: fragment("lower(?)", u.email) in ^emails,
      select: {fragment("lower(?)", u.email), struct(u, @user_fields), struct(p, @profile_fields)}
    )
    |> Repo.all(log: false)
    |> Map.new(fn {email, user, profile} ->
      {email, %{user | profile: profile}}
    end)
  end

  @doc "Locks the account found by the native case-insensitive email index."
  @spec lock_user(String.t()) :: UserSchema.t() | nil
  def lock_user(email) do
    # Native profile bootstrap takes an FK key-share lock. Permit that lock
    # while serializing updates to the account and claims.
    Repo.one(
      from(u in UserSchema,
        where: fragment("lower(?)", u.email) == ^email,
        lock: "FOR NO KEY UPDATE"
      ),
      log: false
    )
  end

  @doc "Locks an existing profile so a concurrent dashboard edit cannot be overwritten."
  @spec lock_profile(integer()) :: ProfileSchema.t() | nil
  def lock_profile(user_id) do
    Repo.one(from(p in ProfileSchema, where: p.user_id == ^user_id, lock: "FOR NO KEY UPDATE"))
  end

  @doc "Reads the committed publication stamp for the exact applied user."
  @spec page_published?(pos_integer()) :: boolean()
  def page_published?(user_id) do
    Repo.exists?(
      from(p in ProfileSchema,
        where: p.user_id == ^user_id and not is_nil(p.booking_page_published_at)
      )
    )
  end
end
