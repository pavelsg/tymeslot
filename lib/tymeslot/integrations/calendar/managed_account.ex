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

  defp occupied?(row, {url, _username} = candidate, _candidate_id) do
    # Dashboard reconnections can replace the login without rewriting the
    # account ID. The native unique index still reserves that old ID, and
    # the current login must be checked as well.
    identity(row.provider_account_id) == candidate or
      (is_binary(row.base_url) and canonical_url(row.base_url) == url and
         actual_login?(row.username_encrypted, candidate))
  end

  defp actual_login?(encrypted, {_url, username}) do
    case Encryption.decrypt_with_status(encrypted) do
      {:ok, ^username} -> true
      _different_or_unreadable -> false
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
