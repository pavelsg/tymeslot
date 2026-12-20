defmodule Tymeslot.Integrations.Calendar.ManagedAccount do
  @moduledoc """
  Compares managed CalDAV account identities with existing connections,
  including the older IDs produced before the base URL was normalized.
  """

  alias Tymeslot.Integrations.Calendar.{
    CalendarIntegrationSchema,
    CalendarManagedIntegrationQueries
  }

  alias Tymeslot.Integrations.Calendar.Shared.PathUtils
  alias Tymeslot.Security.Encryption

  @type identity :: {String.t(), String.t()}

  @doc "Normalizes the server portion of a native account ID without changing the login."
  @spec identity(String.t() | nil) :: identity() | nil
  def identity(account_id) when is_binary(account_id) do
    case String.split(account_id, "||", parts: 2) do
      [url, username] when url != "" and username != "" -> {canonical_url(url), username}
      _malformed -> nil
    end
  end

  def identity(nil), do: nil

  @doc "Checks whether the row's recorded account and actual credentials identify the same CalDAV account."
  @spec consistent?(CalendarIntegrationSchema.t() | nil) :: boolean()
  def consistent?(nil), do: true

  def consistent?(%CalendarIntegrationSchema{} = row) do
    connection_matches?(row, %{}, row.provider_account_id)
  end

  @doc "Checks the effective connection against a CalDAV account ID using the provided edits."
  @spec connection_matches?(CalendarIntegrationSchema.t() | nil, map(), String.t() | nil) ::
          boolean()
  def connection_matches?(row, attrs, account_id) do
    case identity(account_id) do
      nil -> false
      expected -> connection_identity(row, attrs) == expected
    end
  end

  @doc "Identifies a replacement or a repair whose prior provider state cannot be kept."
  @spec replacement?(CalendarIntegrationSchema.t() | nil, String.t()) :: boolean()
  def replacement?(nil, _account_id), do: false

  def replacement?(%CalendarIntegrationSchema{} = row, account_id) do
    identity(row.provider_account_id) != identity(account_id) or
      not connection_matches?(row, %{}, account_id)
  end

  @doc "Checks any active or paused CalDAV row for a conflicting account."
  @spec conflict?([CalendarIntegrationSchema.t()], String.t() | nil, pos_integer() | nil) ::
          boolean()
  def conflict?(rows, candidate_id, expected_id) do
    candidate = identity(candidate_id)

    candidate != nil and
      Enum.any?(rows, fn
        %{provider: "caldav", id: id} = row when id != expected_id ->
          occupied?(row, candidate, candidate_id)

        _other ->
          false
      end)
  end

  @doc "Refuses a native creation if a managed row occupies the same account."
  @spec allow_creation(map()) :: :ok | {:error, :duplicate_integration}
  def allow_creation(%{provider: "caldav", user_id: user_id, provider_account_id: account_id})
      when is_binary(account_id) do
    if conflict?(CalendarManagedIntegrationQueries.list_for_user(user_id), account_id, nil),
      do: {:error, :duplicate_integration},
      else: :ok
  end

  def allow_creation(_attrs), do: :ok

  defp occupied?(%{provider_account_id: candidate_id}, _candidate, candidate_id), do: true

  defp occupied?(row, candidate, _candidate_id) do
    # A legacy reconnect can leave its previous ID reserved by the unique
    # index while its actual credentials occupy a second account.
    identity(row.provider_account_id) == candidate or connection_identity(row, %{}) == candidate
  end

  defp connection_identity(row, attrs) do
    server = Map.get(attrs, :base_url, row && row.base_url)
    username = Map.get_lazy(attrs, :username, fn -> stored_username(row) end)

    if is_binary(server) and server != "" and is_binary(username) and username != "" do
      {canonical_url(server), username}
    end
  end

  defp stored_username(nil), do: nil

  defp stored_username(%CalendarIntegrationSchema{username_encrypted: ciphertext}) do
    case Encryption.decrypt_with_status(ciphertext) do
      {:ok, username} -> username
      _unreadable -> nil
    end
  end

  defp canonical_url(url) do
    normalized = PathUtils.normalize_base_url(url)

    case URI.new(normalized) do
      {:ok, %URI{host: host} = uri} when is_binary(host) ->
        URI.to_string(%{uri | host: String.downcase(host), authority: nil})

      _invalid ->
        normalized
    end
  end
end
