defmodule Tymeslot.EmailSending.ProvisioningCandidate do
  @moduledoc """
  Plans a project SMTP declaration against one owner's saved revision. Reading
  and comparing a candidate neither charges test quota nor changes the identity.
  """

  alias Ecto.Changeset
  alias Plug.Crypto

  alias Tymeslot.EmailSending.{
    IdentityLifecycle,
    SendingIdentityQueries,
    SendingIdentitySchema,
    Settings
  }

  @max_id 9_223_372_036_854_775_807
  @credentials [:username, :password]
  @credential_keys Enum.map(@credentials, &Atom.to_string/1)
  @enforce_keys [:expected_version, :attrs, :test?, :enabled, :activation_changed?]
  @derive {Inspect, except: [:attrs]}
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          expected_version: :new | Settings.version(),
          attrs: %{String.t() => String.t()},
          test?: boolean(),
          enabled: boolean(),
          activation_changed?: boolean()
        }

  @doc """
  Returns the editable fields to pass to native test-and-save and whether the
  requested activation differs. The expected version must still match during
  apply. Pass `nil` to preview a declaration for an account that does not exist.

  Omitted credentials stay bound to the saved endpoint. Matching supplied
  credentials count as unchanged unless submitted for a different endpoint.
  A disable-only declaration does not require credentials or test evidence.
  """
  @spec prepare(pos_integer() | nil, map()) :: {:ok, t()} | {:error, :invalid_manifest}
  def prepare(user_id, attrs)
      when (is_nil(user_id) or (is_integer(user_id) and user_id in 1..@max_id)) and is_map(attrs) and
             not is_struct(attrs) do
    if valid_fields?(attrs) do
      saved = user_id && SendingIdentityQueries.get_for_user(user_id)
      plan(saved || %SendingIdentitySchema{}, attrs)
    else
      {:error, :invalid_manifest}
    end
  end

  def prepare(_user_id, _attrs), do: {:error, :invalid_manifest}

  defp plan(settings, %{"enabled" => false} = attrs) when map_size(attrs) == 1,
    do: {:ok, candidate(settings, %{}, false, false)}

  defp plan(settings, attrs) do
    {enabled, edits} = Map.pop(attrs, "enabled", settings.enabled)
    params = Settings.with_security_port(edits)
    changeset = SendingIdentitySchema.changeset(settings, params)

    with true <- changeset.valid?,
         {:ok, changeset} <- compare_credentials(changeset) do
      changed_keys = Enum.map(Map.keys(changeset.changes), &Atom.to_string/1)
      test? = changeset.changes != %{} or IdentityLifecycle.tested(settings) != :ok
      {:ok, candidate(settings, Map.take(params, changed_keys), test?, enabled)}
    else
      _invalid -> {:error, :invalid_manifest}
    end
  end

  defp candidate(settings, attrs, test?, enabled) do
    version = if settings.id, do: {settings.id, settings.revision}, else: :new

    %__MODULE__{
      expected_version: version,
      attrs: attrs,
      test?: test?,
      enabled: enabled,
      activation_changed?: enabled != settings.enabled
    }
  end

  defp valid_fields?(attrs) do
    text_keys = SendingIdentitySchema.fields() -- [:port | @credentials]
    text_keys = Enum.map(text_keys, &Atom.to_string/1)

    Enum.all?(attrs, fn {key, value} ->
      cond do
        key == "enabled" ->
          is_boolean(value)

        key in @credential_keys ->
          is_binary(value) and String.valid?(value) and String.trim(value) != ""

        key in text_keys ->
          is_binary(value) and String.valid?(value)

        true ->
          false
      end
    end)
  end

  defp compare_credentials(changeset) do
    if Changeset.changed?(changeset, :host) or Changeset.changed?(changeset, :port) do
      # The native changeset already requires both credentials on an endpoint move.
      {:ok, changeset}
    else
      Enum.reduce_while(@credentials, {:ok, changeset}, fn field, {:ok, acc} ->
        case compare_credential(acc, field) do
          {:ok, changeset} -> {:cont, {:ok, changeset}}
          :unreadable -> {:halt, :unreadable}
        end
      end)
    end
  end

  defp compare_credential(changeset, field) do
    supplied = Changeset.get_change(changeset, field)

    case SendingIdentitySchema.decrypt_credential(changeset.data, field) do
      {:ok, stored} when is_binary(stored) and stored != "" ->
        if supplied && Crypto.secure_compare(supplied, stored) do
          {:ok, Changeset.delete_change(changeset, field)}
        else
          {:ok, changeset}
        end

      _unreadable when is_binary(supplied) ->
        {:ok, changeset}

      _unreadable ->
        :unreadable
    end
  end
end
