defmodule Tymeslot.Provisioning.Profile do
  @moduledoc """
  Compares and applies the managed fields of an operator-provisioned profile.

  The caller owns the account transaction and locks any existing profile.
  Bootstrap uses the native default schedule and meeting types exactly once.
  """

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Availability
  alias Tymeslot.Locales
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.{EmbedDomains, ProfileQueries, ProfileSchema, Usernames}
  alias Tymeslot.Provisioning.Report

  @managed_fields ~w(full_name timezone username content_locale allowed_embed_domains)a

  @doc "Returns the profile identity and the persisted values of submitted fields."
  @spec managed_values(ProfileSchema.t() | nil, map()) :: {integer(), map()} | nil
  def managed_values(nil, _attrs), do: nil

  def managed_values(%ProfileSchema{} = profile, attrs) when is_map(attrs) do
    fields = Enum.filter(@managed_fields, &Map.has_key?(attrs, Atom.to_string(&1)))
    {profile.id, Map.take(profile, fields)}
  end

  @doc "Whether a validated declaration requires a profile insert or update."
  @spec changed?(ProfileSchema.t() | nil, map()) :: boolean()
  def changed?(nil, _attrs), do: true

  def changed?(%ProfileSchema{} = profile, attrs) when is_map(attrs),
    do: operations(profile, attrs) != {:ok, []}

  @doc "Validates profile settings with native changesets. The username policy is checked separately."
  @spec validate_fields(ProfileSchema.t() | nil, map()) :: :ok | {:error, :invalid_manifest}
  def validate_fields(profile, attrs) do
    with {:ok, _operations} <- operations(profile || %ProfileSchema{}, attrs), do: :ok
  end

  @doc """
  Bootstraps or updates a profile within the caller's transaction.

  Returns a sanitized failure for the caller to roll back. The user must
  already carry its effective locale, including any settings saved in this
  transaction. An existing profile is passed as the locked, current row.
  A username attempt still charges the native quota at write time. The
  success flag tells the caller to invalidate availability after commit.
  """
  @spec apply(UserSchema.t(), ProfileSchema.t() | nil, map()) ::
          {:ok, :created | :updated | :unchanged, boolean()} | {:error, Report.error_code()}
  def apply(%UserSchema{id: user_id} = user, nil, attrs) when is_integer(user_id) do
    # insert_with_defaults is the core of get_or_create_profile for callers
    # that must atomically roll back both the profile and its owning account.
    locale =
      Locales.resolve(
        [user.locale, user.detected_locale],
        Locales.admin_default_locale(),
        :admin
      )

    case Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
           Profiles.insert_with_defaults(user_id)
         end) do
      {:ok, profile} ->
        with {:ok, _outcome, availability?} <- apply_edits(profile, attrs),
             do: {:ok, :created, availability?}

      {:error, %Changeset{errors: errors}} ->
        if Keyword.has_key?(errors, :user_id),
          do: {:error, :concurrent_change},
          else: {:error, :dependency_failed}

      {:error, _reason} ->
        {:error, :dependency_failed}
    end
  end

  def apply(%UserSchema{id: user_id}, %ProfileSchema{user_id: user_id} = profile, attrs)
      when is_integer(user_id),
      do: apply_edits(profile, attrs)

  def apply(_user, _profile, _attrs), do: {:error, :invalid_manifest}

  @doc "Refreshes availability after a committed basic-details change."
  @spec after_commit(pos_integer(), boolean()) :: :ok
  def after_commit(user_id, true), do: Availability.changed(user_id)
  def after_commit(_user_id, false), do: :ok

  defp apply_edits(profile, attrs) do
    case operations(profile, attrs) do
      {:ok, []} ->
        {:ok, :unchanged, false}

      {:ok, edits} ->
        with {:ok, _profile} <- Enum.reduce_while(edits, {:ok, profile}, &perform_edit/2),
             do: {:ok, :updated, List.keymember?(edits, :basic, 0)}

      {:error, code} ->
        {:error, code}
    end
  end

  defp operations(profile, attrs) when is_map(attrs) do
    changes = [
      basic_edit(profile, Map.take(attrs, ["full_name", "timezone"])),
      locale_edit(profile, Map.fetch(attrs, "content_locale")),
      embed_edit(profile, Map.fetch(attrs, "allowed_embed_domains")),
      username_edit(profile, Map.fetch(attrs, "username"))
    ]

    if :invalid in changes,
      do: {:error, :invalid_manifest},
      else: {:ok, Enum.reject(changes, &is_nil/1)}
  end

  defp operations(_profile, _attrs), do: {:error, :invalid_manifest}

  defp basic_edit(profile, params) do
    edit(ProfileSchema.basic_changeset(profile, params), :basic, params)
  end

  defp locale_edit(profile, {:ok, locale}) do
    params = %{"content_locale" => locale}

    edit(
      ProfileSchema.booking_languages_changeset(profile, params),
      :locale,
      params
    )
  end

  defp locale_edit(_profile, :error), do: nil

  defp embed_edit(profile, {:ok, domains}) when is_list(domains) do
    edit(
      ProfileSchema.embed_domains_changeset(profile, %{
        allowed_embed_domains: EmbedDomains.normalize(domains)
      }),
      :embed,
      domains
    )
  end

  defp embed_edit(_profile, :error), do: nil
  defp embed_edit(_profile, _invalid), do: :invalid

  defp username_edit(%ProfileSchema{username: stored}, {:ok, username})
       when is_binary(username) do
    candidate = String.trim(username)
    if candidate != stored, do: {:username, candidate}
  end

  defp username_edit(_profile, :error), do: nil
  defp username_edit(_profile, _invalid), do: :invalid

  defp edit(%Changeset{valid?: false}, _kind, _params), do: :invalid
  defp edit(%Changeset{changes: changes}, _kind, _params) when map_size(changes) == 0, do: nil
  defp edit(%Changeset{}, kind, params), do: {kind, params}

  defp perform_edit({kind, params}, {:ok, profile}) do
    case write(kind, profile, params) do
      {:ok, updated} ->
        {:cont, {:ok, updated}}

      {:error, {:code, code}} ->
        {:halt, {:error, code}}

      {:error, reason} ->
        {:halt, {:error, edit_error(reason)}}
    end
  end

  # Profiles.update_basic_details/2 broadcasts immediately. Use its native
  # query here so subscribers only hear about the update after our commit.
  defp write(:basic, profile, params), do: ProfileQueries.update_basic(profile, params)
  defp write(:locale, profile, params), do: Profiles.update_booking_languages(profile, params)

  defp write(:embed, profile, domains),
    do: Profiles.update_allowed_embed_domains(profile, domains)

  defp write(:username, profile, candidate) do
    case Profiles.username_status(profile, candidate) do
      :ok -> Usernames.change_with_reason(profile, candidate)
      :taken -> {:error, {:code, :username_conflict}}
      :unchanged -> {:ok, profile}
      _invalid -> {:error, {:code, :concurrent_change}}
    end
  end

  defp edit_error(:rate_limited), do: :username_rate_limited

  defp edit_error(%Changeset{} = changeset) do
    if Profiles.username_error(changeset) == :taken,
      do: :username_conflict,
      else: :concurrent_change
  end

  defp edit_error(_reason), do: :concurrent_change
end
