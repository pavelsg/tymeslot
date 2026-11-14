defmodule Tymeslot.Provisioning.PreflightQueries do
  @moduledoc """
  Reads the account and profile state needed to validate a project declaration.
  """
  import Ecto.Query

  alias Tymeslot.Auth.UserSchema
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

  @doc """
  Looks up all declared addresses using the native case-insensitive unique
  index, including legacy mixed-case rows. Auth credentials stay in the DB.
  """
  @spec users_by_email([String.t()]) :: %{String.t() => UserSchema.t()}
  def users_by_email(emails) do
    from(u in UserSchema,
      left_join: p in assoc(u, :profile),
      where: fragment("lower(?)", u.email) in ^emails,
      select: {struct(u, @user_fields), struct(p, @profile_fields)}
    )
    |> Repo.all(log: false)
    |> Map.new(fn {user, profile} ->
      {String.downcase(user.email), %{user | profile: profile}}
    end)
  end
end
