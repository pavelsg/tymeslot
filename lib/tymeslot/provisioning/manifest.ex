defmodule Tymeslot.Provisioning.Manifest do
  @moduledoc """
  Decodes the wire format for one project provisioning invocation.

  Keys stay strings and only supplied fields are retained. An ordered JSON
  object preserves duplicate keys until their normalized identities can be
  checked. Domain validation against live accounts or an effective theme
  belongs to preflight.
  """

  alias Jason.OrderedObject
  alias Tymeslot.Provisioning.Availability
  alias Tymeslot.Security.FieldValidators.EmailValidator
  alias Tymeslot.ThemeCustomizations.Specs
  alias Tymeslot.Themes.Catalog

  @enforce_keys [:project_id, :accounts]
  @derive {Inspect, only: [:project_id]}
  defstruct [:project_id, :accounts, :branding]

  @type t :: %__MODULE__{
          project_id: String.t(),
          accounts: %{String.t() => map()},
          branding: map() | nil
        }
  @type error :: {:error, String.t() | nil, :invalid_manifest}

  @account %{"name" => :string, "locale" => :string, "password_hash" => :string}
  @profile %{
    "full_name" => :string,
    "username" => :string,
    "timezone" => :string,
    "content_locale" => :string,
    "allowed_embed_domains" => :strings
  }
  @smtp %{
    "enabled" => :boolean,
    "host" => :string,
    "security" => :string,
    "username" => :string,
    "password" => :string,
    "from_address" => :string,
    "from_name" => :string
  }
  @calendar %{
    "provider" => :string,
    "name" => :string,
    "base_url" => :string,
    "subscription_url" => :string,
    "username" => :string,
    "password" => :string,
    "calendar_paths" => :strings,
    "enabled" => :boolean
  }

  @doc """
  Validates UTF-8 JSON and returns its normalized declaration or a safe error.

  On malformed JSON, or if there is no unambiguous valid project ID, the
  error carries a nil ID. Parser errors can contain the entire input and must
  never cross this boundary.
  """
  @spec decode(term()) :: {:ok, t()} | error()
  def decode(json) when is_binary(json) do
    with true <- String.valid?(json),
         {:ok, %OrderedObject{values: fields} = object} <-
           Jason.decode(json, objects: :ordered_objects) do
      decode_manifest(object, declared_project_id(fields))
    else
      _invalid -> {:error, nil, :invalid_manifest}
    end
  end

  def decode(_other), do: {:error, nil, :invalid_manifest}

  @doc "Whether an identifier is a v1 hosting project key suitable for a report."
  @spec valid_project_id?(term()) :: boolean()
  def valid_project_id?(id) when is_binary(id), do: Regex.match?(~r/\A[a-z][a-z0-9-]{0,19}\z/, id)
  def valid_project_id?(_other), do: false

  @doc "Whether the managed key is a lowercase slug that fits the indexed column."
  @spec valid_calendar_key?(term()) :: boolean()
  def valid_calendar_key?(key) when is_binary(key) and byte_size(key) <= 255,
    do: Regex.match?(~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/, key)

  def valid_calendar_key?(_other), do: false

  defp declared_project_id(fields) do
    case for({"project_id", value} <- fields, do: value) do
      [id] -> if valid_project_id?(id), do: id
      _absent_or_ambiguous -> nil
    end
  end

  defp decode_manifest(_object, nil), do: {:error, nil, :invalid_manifest}

  defp decode_manifest(object, project_id) do
    case decode_value(object, schema()) do
      {:ok, %{"schema_version" => 1, "accounts" => accounts} = manifest}
      when map_size(accounts) > 0 ->
        {:ok,
         %__MODULE__{project_id: project_id, accounts: accounts, branding: manifest["branding"]}}

      _invalid ->
        {:error, project_id, :invalid_manifest}
    end
  end

  defp schema do
    branding = %{"logo" => :logo, "theme" => %{"name" => :string, "settings" => theme_fields()}}
    email_branding = %{"name" => :string, "accent_color" => :string, "logo" => :logo}

    resources = %{
      "account" => @account,
      "profile" => @profile,
      "availability" => Availability.manifest_fields(),
      "branding" => branding,
      "smtp" => @smtp,
      "calendars" => {:calendars, @calendar}
    }

    %{
      "schema_version" => :integer,
      "project_id" => :string,
      "branding" => Map.put(branding, "email", email_branding),
      "accounts" => {:accounts, resources}
    }
  end

  # A theme can share an option group's Ecto types while omitting some of
  # its uploads. Exclude storage fields across the whole catalog, including
  # the fields declared by locally registered theme specs.
  defp theme_fields do
    specs = Enum.map(Catalog.all(), fn {_key, facts} -> facts.customization_spec end)
    asset_fields = Enum.flat_map(specs, fn spec -> Keyword.keys(spec.asset_fields()) end)

    for spec <- specs,
        {key, type} <- Specs.setting_types(spec),
        key not in asset_fields,
        into: %{} do
      {Atom.to_string(key), type}
    end
  end

  defp decode_value(value, :string) do
    if text?(value), do: {:ok, value}, else: :error
  end

  defp decode_value(value, :integer) when is_integer(value), do: {:ok, value}
  defp decode_value(value, :boolean) when is_boolean(value), do: {:ok, value}

  defp decode_value(list, :strings) when is_list(list) do
    if Enum.all?(list, &text?/1), do: {:ok, list}, else: :error
  end

  defp decode_value(value, :logo) do
    case decode_value(value, %{"file" => :string, "sha256" => :string}) do
      {:ok, %{"file" => _path, "sha256" => _digest}} = result -> result
      _invalid -> :error
    end
  end

  defp decode_value(%OrderedObject{values: pairs}, shape) when is_map(shape) or is_tuple(shape) do
    Enum.reduce_while(pairs, {:ok, %{}}, fn {raw_key, raw_value}, {:ok, fields} ->
      with {:ok, key, type} <- field(shape, raw_key),
           false <- Map.has_key?(fields, key),
           {:ok, value} <- decode_value(raw_value, type) do
        {:cont, {:ok, Map.put(fields, key, value)}}
      else
        _invalid -> {:halt, :error}
      end
    end)
  end

  defp decode_value(_value, _type), do: :error

  # JSON permits escaped NUL but PostgreSQL text cannot represent it.
  defp text?(value), do: is_binary(value) and not String.contains?(value, <<0>>)

  defp field({:accounts, resource_fields}, key) do
    email = key |> String.trim() |> String.downcase()

    if EmailValidator.validate(email) == :ok and length(String.to_charlist(email)) <= 255,
      do: {:ok, email, resource_fields},
      else: :error
  end

  defp field({:calendars, calendar_fields}, key) do
    if valid_calendar_key?(key), do: {:ok, key, calendar_fields}, else: :error
  end

  defp field(fields, key) when is_map(fields) do
    case Map.fetch(fields, key) do
      {:ok, type} -> {:ok, key, type}
      :error -> :error
    end
  end
end
