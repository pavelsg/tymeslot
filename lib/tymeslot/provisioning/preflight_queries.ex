defmodule Tymeslot.Provisioning.PreflightQueries do
  @moduledoc """
  Reads the account and profile state needed to validate a project declaration.
  """
  import Ecto.Query

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Provisioning.ClaimSchema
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

  @doc "Rereads an address and its claims to settle a concurrent account insert."
  @spec ownership_by_email([String.t()]) ::
          %{String.t() => {UserSchema.t() | nil, [ClaimSchema.t()]}}
  def ownership_by_email(emails) do
    emails
    |> bindings(List.duplicate(nil, length(emails)))
    |> Map.new(fn {email, user, claims, _available?} -> {email, {user, claims}} end)
  end

  @doc """
  Reads each address, profile, claims and requested username occupancy in
  one statement. The availability check and the write baseline see the same
  commit. Starting with the addresses keeps stale claims visible even when
  the user row is missing.
  """
  @spec identity_by_email(%{String.t() => String.t() | nil}) ::
          %{String.t() => {UserSchema.t() | nil, [ClaimSchema.t()], boolean()}}
  def identity_by_email(usernames_by_email) do
    {emails, usernames} = Enum.unzip(usernames_by_email)
    usernames = Enum.map(usernames, &(&1 && String.downcase(String.trim(&1))))

    emails
    |> bindings(usernames)
    |> Map.new(fn {email, user, claims, available?} -> {email, {user, claims, available?}} end)
  end

  defp bindings(emails, usernames) do
    from(
      address in fragment(
        "SELECT * FROM unnest(?::text[], ?::text[]) AS requested(email, username)",
        type(^emails, {:array, :string}),
        type(^usernames, {:array, :string})
      ),
      left_join: u in UserSchema,
      on: fragment("lower(?)", u.email) == address.email,
      left_join: p in assoc(u, :profile),
      left_join: by_email in ClaimSchema,
      on: by_email.email == address.email,
      left_join: by_user in ClaimSchema,
      on: by_user.user_id == u.id,
      left_join: occupant in ProfileSchema,
      on: fragment("lower(?)", occupant.username) == address.username,
      select:
        {address.email, struct(u, @user_fields), struct(p, @profile_fields), by_email, by_user,
         is_nil(occupant.id)}
    )
    |> Repo.all(log: false)
    |> Enum.map(fn {email, user, profile, by_email, by_user, available?} ->
      claims = Enum.uniq(Enum.reject([by_email, by_user], &is_nil/1))
      {email, user && %{user | profile: profile}, claims, available?}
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
