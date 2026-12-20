defmodule Tymeslot.Integrations.Calendar.ManagedAccount do
  @moduledoc """
  Compares CalDAV account identities with stored connections and recognizes
  historical backfill IDs when an unmanaged account reconnects.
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

  def replacement?(%CalendarIntegrationSchema{} = row, account_id),
    do: reconnect_kind(row, account_id) == :replacement

  @doc """
  Classifies a CalDAV reconnect using the stored endpoint and decrypted
  login. A verified same-account reconnect can upgrade a historical
  backfill ID without discarding provider state. Managed rows always need
  a consistent recorded binding to keep that state.
  """
  @spec reconnect_kind(CalendarIntegrationSchema.t(), String.t()) ::
          :same_account | :backfilled_account | :replacement
  def reconnect_kind(%CalendarIntegrationSchema{} = row, account_id) do
    candidate = identity(account_id)
    actual = connection_identity(row, %{})

    cond do
      is_nil(candidate) or candidate != actual -> :replacement
      identity(row.provider_account_id) == candidate -> :same_account
      backfilled_id?(row, actual) -> :backfilled_account
      true -> :replacement
    end
  end

  defp backfilled_id?(
         %CalendarIntegrationSchema{provider: "caldav", managed_key: nil, provider_account_id: id} =
           row,
         {server, _username}
       )
       when is_integer(row.id) and is_binary(id) do
    case String.split(id, "||", parts: 2) do
      [url] ->
        canonical_url(url) == server

      [url, suffix] ->
        canonical_url(url) == server and suffix == Integer.to_string(row.id) and
          CalendarManagedIntegrationQueries.predates_account_ids?(row)
    end
  end

  defp backfilled_id?(_row, _actual), do: false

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

  @doc "Refuses a native creation if an active or paused CalDAV row holds the same account."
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
    # The unique index still reserves recorded IDs. Also compare the actual
    # login so a historical or stale ID cannot hide an occupied account.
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
