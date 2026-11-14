defmodule Tymeslot.Provisioning.Identity do
  @moduledoc """
  Read-only account and profile checks for an operator declaration.
  """
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.{EmbedDomains, ProfileSchema}
  alias Tymeslot.Security.Password

  @doc "Checks create-only credentials and the editable account fields."
  @spec account(UserSchema.t() | nil, map()) :: :ok | {:error, atom()}
  def account(%UserSchema{deletion_scheduled_at: %DateTime{}}, _attrs),
    do: {:error, :account_claim_conflict}

  def account(user, attrs) do
    cond do
      is_nil(user) and not Password.valid_encoded_hash?(attrs["password_hash"]) ->
        {:error, :initial_hash_required}

      UserSchema.provisioning_settings_changeset(user || %UserSchema{}, attrs).valid? ->
        :ok

      true ->
        {:error, :invalid_manifest}
    end
  end

  @doc "Checks the native booking profile fields and published username namespace."
  @spec profile(ProfileSchema.t() | nil, map(), map()) :: :ok | {:error, atom()}
  def profile(stored, attrs, username_counts) do
    profile = stored || %ProfileSchema{}

    with :ok <- username(profile, attrs["username"], username_counts),
         true <- ProfileSchema.basic_changeset(profile, attrs).valid?,
         true <- languages_valid?(profile, attrs),
         true <- embeds_valid?(profile, attrs) do
      :ok
    else
      false -> {:error, :invalid_manifest}
      {:error, code} -> {:error, code}
    end
  end

  defp languages_valid?(profile, %{"content_locale" => _value} = attrs),
    do: ProfileSchema.booking_languages_changeset(profile, attrs).valid?

  defp languages_valid?(_profile, _attrs), do: true

  defp embeds_valid?(profile, %{"allowed_embed_domains" => domains}),
    do:
      ProfileSchema.embed_domains_changeset(profile, %{
        allowed_embed_domains: EmbedDomains.normalize(domains)
      }).valid?

  defp embeds_valid?(_profile, _attrs), do: true

  defp username(_profile, nil, _counts), do: :ok

  defp username(profile, candidate, counts) do
    if counts[String.downcase(String.trim(candidate))] > 1 do
      {:error, :username_conflict}
    else
      case Profiles.username_status(profile, candidate) do
        status when status in [:unchanged, :ok] -> :ok
        :taken -> {:error, :username_conflict}
        _invalid -> {:error, :invalid_manifest}
      end
    end
  end
end
